/// Hardened Encrypted WebSocket + X25519 + ChaCha20-Poly1305 AEAD RPC Client
/// for relaying commands, PC control inputs, and signed self-update triggers
/// from the Control Server to remote LAN Host Agents (`:8765`).
///
/// Mirrors `apps/web/agentRpc.ts` using `ainet_core`'s `CryptoVaultSession`
/// and `BinaryPacket`, with strict SSRF validation, TLS SHA-256 fingerprint
/// pinning (`wss://`), mutual ECDH authentication, anti-downgrade guards,
/// and guaranteed secret zeroization on teardown.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/crypto.dart';
import 'package:ainet_core/protocol.dart';
import 'package:ainet_core/security.dart';
import 'package:crypto/crypto.dart' as crypto_pkg;

class RemoteRpcResult<T> {
  const RemoteRpcResult({
    required this.ok,
    this.data,
    this.error,
    this.offline = false,
    this.requiresHostApproval = false,
    this.statusCode = 200,
    this.approvalPayload,
  });

  final bool ok;
  final T? data;
  final String? error;
  final bool offline;
  final bool requiresHostApproval;
  final int statusCode;
  final Map<String, dynamic>? approvalPayload;
}

typedef TcpProbeCallback = Future<({bool open, int rttMs})> Function(
  String host,
  int port, {
  Duration timeout,
});

class RemoteAgentRpc {
  RemoteAgentRpc({
    AeadBackend? aeadBackend,
    TcpProbeCallback? tcpProbe,
  })  : _aeadBackend = aeadBackend,
        _tcpProbe = tcpProbe ?? defaultTcpProbe;

  final AeadBackend? _aeadBackend;
  final TcpProbeCallback _tcpProbe;

  static String? normalizeCertSha256(String? raw) {
    if (raw == null) return null;
    final String cleaned = raw.replaceAll(RegExp(r'[:\s-]'), '').toLowerCase();
    if (cleaned.isEmpty) return null;
    return RegExp(r'^[0-9a-f]{64}$').hasMatch(cleaned) ? cleaned : null;
  }

  static Future<({bool open, int rttMs})> defaultTcpProbe(
    String host,
    int port, {
    Duration timeout = const Duration(milliseconds: 550),
  }) async {
    final Stopwatch sw = Stopwatch()..start();
    try {
      final Socket sock = await Socket.connect(host, port, timeout: timeout);
      sw.stop();
      sock.destroy();
      return (open: true, rttMs: sw.elapsedMilliseconds);
    } catch (_) {
      sw.stop();
      return (open: false, rttMs: sw.elapsedMilliseconds);
    }
  }

  Future<({bool open, int rttMs})> probeTcpPort(
    String host,
    int port, {
    Duration timeout = const Duration(milliseconds: 550),
  }) {
    return _tcpProbe(host, port, timeout: timeout);
  }

  /// Opens an authenticated AEAD WebSocket session to [targetHost]:[port],
  /// runs [onVaultReady] once `OK_ECDH_VAULT` is established, and forwards
  /// decrypted frames to [onDecryptedFrame] until [finish] is invoked.
  Future<RemoteRpcResult<T>> run<T>({
    required String targetHost,
    int port = kDefaultWsPort,
    required String secret,
    bool? useTls,
    String? tlsFingerprint,
    Duration timeout = const Duration(seconds: 15),
    Duration probeTimeout = const Duration(milliseconds: 550),
    required void Function(
      bool Function(int opcode, List<int> plaintext) sendEncrypted,
      void Function(RemoteRpcResult<T> result) finish,
    ) onVaultReady,
    required void Function(
      int opcode,
      Uint8List payload,
      void Function(RemoteRpcResult<T> result) finish,
    ) onDecryptedFrame,
  }) async {
    final String host = targetHost.trim();
    if (!isAllowedAgentTargetIp(host)) {
      return RemoteRpcResult<T>(
        ok: false,
        statusCode: HttpStatus.badRequest,
        error: 'Invalid or disallowed target host IP (LAN/loopback only)',
      );
    }
    if (port < 1 || port > 65535) {
      return RemoteRpcResult<T>(
        ok: false,
        statusCode: HttpStatus.badRequest,
        error: 'Invalid target Host Agent port: $port',
      );
    }

    final String cleanSecret = secret.trim();
    if (cleanSecret.isEmpty) {
      return RemoteRpcResult<T>(
        ok: false,
        statusCode: HttpStatus.internalServerError,
        error: 'Missing Host Agent authentication secret (PSK).',
      );
    }

    String? normalizedPin;
    if (tlsFingerprint != null && tlsFingerprint.trim().isNotEmpty) {
      normalizedPin = normalizeCertSha256(tlsFingerprint);
      if (normalizedPin == null) {
        return RemoteRpcResult<T>(
          ok: false,
          statusCode: HttpStatus.badRequest,
          error: 'Invalid pinned TLS SHA-256 fingerprint (expected 64 hex chars)',
        );
      }
    }

    final ({bool open, int rttMs}) probe =
        await _tcpProbe(host, port, timeout: probeTimeout);
    if (!probe.open) {
      return RemoteRpcResult<T>(
        ok: false,
        offline: true,
        statusCode: HttpStatus.serviceUnavailable,
        error: 'Target Host Agent daemon at $host:$port is offline',
      );
    }

    final Completer<RemoteRpcResult<T>> completer =
        Completer<RemoteRpcResult<T>>();
    final String wsHost = host.contains(':') && !host.startsWith('[')
        ? '[$host]'
        : host;

    bool settled = false;
    WebSocket? ws;
    HttpClient? customHttpClient;
    StreamSubscription<Object?>? sub;
    CryptoVaultSession? vault;
    Timer? timer;

    bool authenticated = false;
    bool challengeResponded = false;
    bool vaultReady = false;
    bool readyFired = false;

    String currentScheme =
        (useTls == true || (useTls == null && normalizedPin != null))
            ? 'wss'
            : 'ws';
    bool fallbackAttempted = useTls != null;

    void cleanupSocket() {
      try {
        sub?.cancel();
      } catch (_) {}
      sub = null;
      try {
        ws?.close(1000, 'RPC complete');
      } catch (_) {}
      ws = null;
      try {
        customHttpClient?.close(force: true);
      } catch (_) {}
      customHttpClient = null;
    }

    void finish(RemoteRpcResult<T> result) {
      if (settled) return;
      settled = true;
      timer?.cancel();
      timer = null;
      try {
        vault?.close();
      } catch (_) {}
      vault = null;
      cleanupSocket();
      if (!completer.isCompleted) {
        completer.complete(result);
      }
    }

    bool safeSend(Uint8List frame) {
      final WebSocket? sock = ws;
      if (sock == null || sock.readyState != WebSocket.open) {
        finish(RemoteRpcResult<T>(
          ok: false,
          statusCode: HttpStatus.serviceUnavailable,
          error: 'Host Agent socket closed before message dispatch',
        ));
        return false;
      }
      try {
        sock.add(frame);
        return true;
      } catch (e) {
        finish(RemoteRpcResult<T>(
          ok: false,
          statusCode: HttpStatus.badGateway,
          error: 'Failed to transmit message to Host Agent: $e',
        ));
        return false;
      }
    }

    bool sendEncrypted(int opcode, List<int> plaintext) {
      final CryptoVaultSession? v = vault;
      if (v == null || !vaultReady) {
        finish(RemoteRpcResult<T>(
          ok: false,
          statusCode: HttpStatus.internalServerError,
          error: 'Encrypted AEAD vault is not established',
        ));
        return false;
      }
      try {
        final Uint8List pt =
            plaintext is Uint8List ? plaintext : Uint8List.fromList(plaintext);
        return safeSend(v.encryptWirePacket(opcode, pt));
      } catch (e) {
        finish(RemoteRpcResult<T>(
          ok: false,
          statusCode: HttpStatus.internalServerError,
          error: 'AEAD encryption failed: $e',
        ));
        return false;
      }
    }

    timer = Timer(timeout, () {
      finish(RemoteRpcResult<T>(
        ok: false,
        statusCode: HttpStatus.gatewayTimeout,
        error: 'Timed out waiting for Host Agent at $wsHost:$port',
      ));
    });

    Future<void> openSocket(String scheme) async {
      if (settled) return;
      currentScheme = scheme;
      authenticated = false;
      challengeResponded = false;
      vaultReady = false;
      readyFired = false;
      try {
        vault?.close();
      } catch (_) {}
      vault = null;
      cleanupSocket();

      try {
        WebSocket sock;
        if (scheme == 'wss') {
          final HttpClient hc = HttpClient()..connectionTimeout = timeout;
          hc.badCertificateCallback = (X509Certificate cert, String _, int __) {
            if (normalizedPin == null || normalizedPin.isEmpty) {
              return false;
            }
            final String actualHex = crypto_pkg.sha256
                .convert(cert.der)
                .toString()
                .toLowerCase();
            return constantTimeEquals(
              utf8.encode(actualHex),
              utf8.encode(normalizedPin),
            );
          };
          customHttpClient = hc;
          sock = await WebSocket.connect(
            'wss://$wsHost:$port',
            customClient: hc,
          ).timeout(timeout);
        } else {
          sock = await WebSocket.connect('ws://$wsHost:$port').timeout(timeout);
        }
        if (settled) {
          await sock.close();
          return;
        }
        ws = sock;
      } catch (e) {
        if (settled) return;
        if (!authenticated && !fallbackAttempted && currentScheme == 'ws') {
          fallbackAttempted = true;
          await openSocket('wss');
          return;
        }
        finish(RemoteRpcResult<T>(
          ok: false,
          statusCode: HttpStatus.badGateway,
          error: 'Failed connecting to $currentScheme://$wsHost:$port: $e',
        ));
        return;
      }

      sub = ws!.listen(
        (Object? rawMsg) {
          if (settled) return;
          if (rawMsg is String) {
            if (vaultReady) {
              finish(RemoteRpcResult<T>(
                ok: false,
                statusCode: HttpStatus.badGateway,
                error:
                    'Anti-downgrade guard: rejected plaintext text frame after AEAD vault lock',
              ));
              return;
            }
            try {
              final Object? parsed = jsonDecode(rawMsg);
              if (parsed is Map && parsed['event'] == 'ERROR') {
                finish(RemoteRpcResult<T>(
                  ok: false,
                  statusCode: HttpStatus.unauthorized,
                  error: (parsed['error'] ?? 'Agent authentication rejected')
                      .toString(),
                ));
                return;
              }
            } catch (_) {}
            finish(RemoteRpcResult<T>(
              ok: false,
              statusCode: HttpStatus.badGateway,
              error:
                  'Rejected unauthenticated plaintext JSON frame (binary OP_AUTH + ECDH AEAD vault required)',
            ));
            return;
          }

          final Uint8List bytes = rawMsg is Uint8List
              ? rawMsg
              : Uint8List.fromList(rawMsg as List<int>);
          final ProtocolHeader? hdr = parseHeader(bytes);
          if (hdr == null || bytes.length != kHeaderSize + hdr.payloadLength) {
            return;
          }
          final Uint8List payload = Uint8List.sublistView(
            bytes,
            kHeaderSize,
            kHeaderSize + hdr.payloadLength,
          );

          if (hdr.opcode == BinaryOpcode.auth) {
            final String statusStr = payload.length <= 64
                ? utf8.decode(payload, allowMalformed: true).trim()
                : '';
            if (statusStr == 'OK_AUTHENTICATED' || statusStr == 'AUTH_OK') {
              authenticated = true;
              vault ??= CryptoVaultSession(
                role: CryptoRole.client,
                preSharedKey: cleanSecret,
                aeadBackend: _aeadBackend,
              );
              safeSend(packPacket(
                BinaryOpcode.auth,
                vault!.buildMutualInitPayload(),
                seq: 2,
                flags: 0x01,
              ));
              return;
            }
            if (statusStr == 'OK_ECDH_VAULT') {
              final CryptoVaultSession? v = vault;
              if (v == null || !v.isEstablished) {
                finish(RemoteRpcResult<T>(
                  ok: false,
                  statusCode: HttpStatus.badGateway,
                  error: 'Unexpected OK_ECDH_VAULT before ECDH key derivation',
                ));
                return;
              }
              vaultReady = true;
              if (!readyFired) {
                readyFired = true;
                try {
                  onVaultReady(sendEncrypted, finish);
                } catch (e) {
                  finish(RemoteRpcResult<T>(
                    ok: false,
                    statusCode: HttpStatus.internalServerError,
                    error: 'onVaultReady callback failed: $e',
                  ));
                }
              }
              return;
            }
            if (payload.length == 16 && !authenticated && !challengeResponded) {
              challengeResponded = true;
              final List<int> mac = crypto_pkg.Hmac(
                crypto_pkg.sha256,
                utf8.encode(cleanSecret),
              ).convert(payload).bytes;
              safeSend(packPacket(BinaryOpcode.auth, mac, seq: hdr.seq));
              return;
            }
            final CryptoVaultSession? v = vault;
            if (authenticated &&
                v != null &&
                !v.isEstablished &&
                payload.length == 91) {
              final Uint8List? resp80 = v.processMutualHostChallenge(payload);
              if (resp80 == null) {
                finish(RemoteRpcResult<T>(
                  ok: false,
                  statusCode: HttpStatus.unauthorized,
                  error: 'Host ECDH mutual authentication failed',
                ));
                return;
              }
              safeSend(packPacket(
                BinaryOpcode.auth,
                resp80,
                seq: 3,
                flags: 0x01,
              ));
              return;
            }
            if (authenticated &&
                v != null &&
                !v.isEstablished &&
                payload.length == 59) {
              finish(RemoteRpcResult<T>(
                ok: false,
                statusCode: HttpStatus.badGateway,
                error:
                    'Rejected unauthenticated 59-byte ECDH challenge (MITM downgrade protection)',
              ));
              return;
            }
            if (statusStr.isNotEmpty) {
              finish(RemoteRpcResult<T>(
                ok: false,
                statusCode: HttpStatus.unauthorized,
                error: statusStr,
              ));
            }
            return;
          }

          if (!vaultReady) {
            if (hdr.opcode == BinaryOpcode.error) {
              final String errStr =
                  utf8.decode(payload, allowMalformed: true).trim();
              finish(RemoteRpcResult<T>(
                ok: false,
                statusCode: HttpStatus.unauthorized,
                error: errStr.isNotEmpty
                    ? errStr
                    : 'Agent authentication rejected',
              ));
            }
            return;
          }

          if ((hdr.flags & ProtocolFlags.encrypted) == 0) {
            if (hdr.opcode == BinaryOpcode.error) {
              finish(RemoteRpcResult<T>(
                ok: false,
                statusCode: HttpStatus.badGateway,
                error: utf8.decode(payload, allowMalformed: true).trim(),
              ));
            }
            return;
          }

          final dec = vault?.decryptWirePacket(bytes);
          if (dec == null) return;

          try {
            onDecryptedFrame(dec.opcode, dec.plaintext, finish);
          } catch (e) {
            finish(RemoteRpcResult<T>(
              ok: false,
              statusCode: HttpStatus.internalServerError,
              error: 'onDecryptedFrame callback failed: $e',
            ));
          }
        },
        onError: (Object err) {
          if (settled) return;
          if (!authenticated && !fallbackAttempted && currentScheme == 'ws') {
            fallbackAttempted = true;
            unawaited(openSocket('wss'));
            return;
          }
          finish(RemoteRpcResult<T>(
            ok: false,
            statusCode: HttpStatus.badGateway,
            error: 'Socket error contacting $currentScheme://$wsHost:$port: $err',
          ));
        },
        onDone: () {
          if (settled) return;
          if (!authenticated && !fallbackAttempted && currentScheme == 'ws') {
            fallbackAttempted = true;
            unawaited(openSocket('wss'));
            return;
          }
          finish(RemoteRpcResult<T>(
            ok: false,
            statusCode: HttpStatus.badGateway,
            error: 'Host Agent closed connection (${ws?.closeCode ?? 1006})',
          ));
        },
        cancelOnError: true,
      );
    }

    unawaited(openSocket(currentScheme));
    return completer.future;
  }

  /// Relays an `OP_SHELL` command over encrypted AEAD WS to a remote Host Agent.
  Future<RemoteRpcResult<Map<String, dynamic>>> executeShell({
    required String targetIp,
    int port = kDefaultWsPort,
    required String secret,
    required String command,
    bool? useTls,
    String? tlsFingerprint,
    Duration timeout = const Duration(seconds: 15),
  }) {
    return run<Map<String, dynamic>>(
      targetHost: targetIp,
      port: port,
      secret: secret,
      useTls: useTls,
      tlsFingerprint: tlsFingerprint,
      timeout: timeout,
      onVaultReady: (sendEncrypted, _) {
        sendEncrypted(BinaryOpcode.shell, utf8.encode(command));
      },
      onDecryptedFrame: (opcode, payload, finish) {
        if (opcode == BinaryOpcode.hitl) {
          try {
            final Object? obj =
                jsonDecode(utf8.decode(payload, allowMalformed: true));
            if (obj is Map && obj['event'] == 'APPROVAL_REQUIRED') {
              finish(RemoteRpcResult<Map<String, dynamic>>(
                ok: false,
                requiresHostApproval: true,
                statusCode: HttpStatus.forbidden,
                error: (obj['reason'] ??
                        'Remote Host Agent requires local desktop approval.')
                    .toString(),
                approvalPayload: Map<String, dynamic>.from(obj),
              ));
            }
          } catch (_) {}
          return;
        }
        if (opcode == BinaryOpcode.shell) {
          try {
            final Object? obj =
                jsonDecode(utf8.decode(payload, allowMalformed: true));
            if (obj is Map) {
              final Map<String, dynamic> map = Map<String, dynamic>.from(obj);
              final String status = (map['status'] ?? '').toString();
              if (status == 'rejected' &&
                  (map['risk_level'] == 'BLOCKED' ||
                      (map['output'] ?? '')
                          .toString()
                          .contains('Firewall Block'))) {
                finish(RemoteRpcResult<Map<String, dynamic>>(
                  ok: false,
                  statusCode: HttpStatus.forbidden,
                  data: map,
                  error: (map['output'] ?? 'Blocked by remote AST firewall')
                      .toString(),
                ));
                return;
              }
              finish(RemoteRpcResult<Map<String, dynamic>>(
                ok: status == 'success',
                statusCode: HttpStatus.ok,
                data: map,
                error: status == 'success'
                    ? null
                    : (map['output'] ?? 'Remote command failed').toString(),
              ));
            }
          } catch (e) {
            finish(RemoteRpcResult<Map<String, dynamic>>(
              ok: false,
              statusCode: HttpStatus.badGateway,
              error: 'Invalid OP_SHELL response from remote host: $e',
            ));
          }
          return;
        }
        if (opcode == BinaryOpcode.error) {
          finish(RemoteRpcResult<Map<String, dynamic>>(
            ok: false,
            statusCode: HttpStatus.badGateway,
            error: utf8.decode(payload, allowMalformed: true).trim(),
          ));
        }
      },
    );
  }

  /// Relays a PC control action (`OP_INPUT` / `OP_AUDIO`) over encrypted AEAD WS
  /// and confirms processing via an encrypted `OP_PING` round-trip.
  Future<RemoteRpcResult<Map<String, dynamic>>> sendPcControl({
    required String targetIp,
    int port = kDefaultWsPort,
    required String secret,
    required Map<String, dynamic> actionPayload,
    bool? useTls,
    String? tlsFingerprint,
    Duration timeout = const Duration(seconds: 8),
  }) {
    final String type =
        (actionPayload['type'] ?? '').toString().trim().toLowerCase();

    late final int opcode;
    late final Map<String, dynamic> wireJson;
    if (type == 'lock_pc' || type == 'lock') {
      opcode = BinaryOpcode.audio;
      wireJson = const <String, dynamic>{'action': 'lock_pc'};
    } else if (type == 'media_control') {
      opcode = BinaryOpcode.audio;
      wireJson = <String, dynamic>{
        'action': (actionPayload['command'] ?? 'play_pause')
            .toString()
            .toLowerCase(),
        if (actionPayload['steps'] is num) 'steps': actionPayload['steps'],
      };
    } else if (type == 'mouse_click' || type == 'mouse_double_click') {
      opcode = BinaryOpcode.input;
      wireJson = <String, dynamic>{
        'action': 'INPUT_EVENT',
        'kind': type == 'mouse_double_click' ? 'double_click' : 'click',
        if (actionPayload['x'] is num) 'x': actionPayload['x'],
        if (actionPayload['y'] is num) 'y': actionPayload['y'],
        'button': (actionPayload['button'] ?? 'left').toString(),
      };
    } else if (type == 'mouse_move') {
      opcode = BinaryOpcode.input;
      wireJson = <String, dynamic>{
        'action': 'INPUT_EVENT',
        'kind': 'move_to',
        'x': actionPayload['x'] is num ? actionPayload['x'] : 0,
        'y': actionPayload['y'] is num ? actionPayload['y'] : 0,
      };
    } else if (type == 'mouse_scroll') {
      opcode = BinaryOpcode.input;
      wireJson = <String, dynamic>{
        'action': 'INPUT_EVENT',
        'kind': 'scroll',
        'dy': actionPayload['dy'] is num ? actionPayload['dy'] : 0,
        if (actionPayload['dx'] is num) 'dx': actionPayload['dx'],
      };
    } else if (type == 'keyboard_type' || type == 'type_text') {
      opcode = BinaryOpcode.input;
      wireJson = <String, dynamic>{
        'action': 'INPUT_EVENT',
        'kind': 'type',
        'text': (actionPayload['text'] ?? '').toString(),
        'press_enter': actionPayload['pressEnter'] == true ||
            actionPayload['press_enter'] == true,
      };
    } else if (type == 'keyboard_hotkey' || type == 'key_combo') {
      opcode = BinaryOpcode.input;
      wireJson = <String, dynamic>{
        'action': 'INPUT_EVENT',
        'kind': 'hotkey',
        if (actionPayload['keys'] != null) 'keys': actionPayload['keys'],
        if (actionPayload['command'] != null)
          'command': actionPayload['command'],
      };
    } else {
      return Future<RemoteRpcResult<Map<String, dynamic>>>.value(
        RemoteRpcResult<Map<String, dynamic>>(
          ok: false,
          statusCode: HttpStatus.badRequest,
          error: 'Unsupported remote PC control action: $type',
        ),
      );
    }

    return run<Map<String, dynamic>>(
      targetHost: targetIp,
      port: port,
      secret: secret,
      useTls: useTls,
      tlsFingerprint: tlsFingerprint,
      timeout: timeout,
      onVaultReady: (sendEncrypted, _) {
        if (!sendEncrypted(opcode, utf8.encode(jsonEncode(wireJson)))) return;
        // Send an ordered encrypted OP_PING so we wait until the peer has
        // processed the preceding OP_INPUT / OP_AUDIO packet before closing.
        sendEncrypted(BinaryOpcode.ping, utf8.encode('ACK'));
      },
      onDecryptedFrame: (rxOpcode, payload, finish) {
        if (rxOpcode == BinaryOpcode.ping) {
          finish(RemoteRpcResult<Map<String, dynamic>>(
            ok: true,
            statusCode: HttpStatus.ok,
            data: <String, dynamic>{
              'opcode': opcode == BinaryOpcode.audio
                  ? '0x09 (OP_AUDIO)'
                  : '0x08 (OP_INPUT)',
              'delivered': true,
            },
          ));
          return;
        }
        if (rxOpcode == BinaryOpcode.error) {
          finish(RemoteRpcResult<Map<String, dynamic>>(
            ok: false,
            statusCode: HttpStatus.forbidden,
            error: utf8.decode(payload, allowMalformed: true).trim(),
          ));
        }
      },
    );
  }

  /// Dispatches a signed `OP_UPDATE_TRIGGER` (`apply` / `check` / `status`)
  /// to a remote LAN Host Agent over encrypted AEAD WS.
  Future<RemoteRpcResult<Map<String, dynamic>>> dispatchUpdateTrigger({
    required String targetIp,
    int port = kDefaultWsPort,
    required String secret,
    required Map<String, dynamic> updatePayload,
    bool? useTls,
    String? tlsFingerprint,
    Duration timeout = const Duration(seconds: 20),
  }) {
    final String reqId = (updatePayload['req_id'] ??
            'upd-${DateTime.now().microsecondsSinceEpoch}')
        .toString();
    final Map<String, dynamic> body = <String, dynamic>{
      'action': 'apply',
      ...updatePayload,
      'req_id': reqId,
    };

    return run<Map<String, dynamic>>(
      targetHost: targetIp,
      port: port,
      secret: secret,
      useTls: useTls,
      tlsFingerprint: tlsFingerprint,
      timeout: timeout,
      onVaultReady: (sendEncrypted, _) {
        sendEncrypted(
          BinaryOpcode.updateTrigger,
          utf8.encode(jsonEncode(body)),
        );
      },
      onDecryptedFrame: (opcode, payload, finish) {
        if (opcode == BinaryOpcode.hitl) {
          try {
            final Object? obj =
                jsonDecode(utf8.decode(payload, allowMalformed: true));
            if (obj is Map && obj['event'] == 'APPROVAL_REQUIRED') {
              finish(RemoteRpcResult<Map<String, dynamic>>(
                ok: false,
                requiresHostApproval: true,
                statusCode: HttpStatus.forbidden,
                error: (obj['reason'] ??
                        'Remote update requires desktop HITL approval')
                    .toString(),
                approvalPayload: Map<String, dynamic>.from(obj),
              ));
            }
          } catch (_) {}
          return;
        }
        if (opcode == BinaryOpcode.updateTrigger) {
          try {
            final Object? obj =
                jsonDecode(utf8.decode(payload, allowMalformed: true));
            if (obj is Map) {
              final Map<String, dynamic> map = Map<String, dynamic>.from(obj);
              final String ev = (map['event'] ?? '').toString();
              final bool isErr = ev == 'UPDATE_ERROR';
              finish(RemoteRpcResult<Map<String, dynamic>>(
                ok: !isErr,
                statusCode: isErr ? HttpStatus.badGateway : HttpStatus.ok,
                data: map,
                error: isErr ? (map['error'] ?? 'Remote update failed').toString() : null,
              ));
            }
          } catch (e) {
            finish(RemoteRpcResult<Map<String, dynamic>>(
              ok: false,
              statusCode: HttpStatus.badGateway,
              error: 'Invalid OP_UPDATE_TRIGGER response: $e',
            ));
          }
          return;
        }
        if (opcode == BinaryOpcode.error) {
          finish(RemoteRpcResult<Map<String, dynamic>>(
            ok: false,
            statusCode: HttpStatus.badGateway,
            error: utf8.decode(payload, allowMalformed: true).trim(),
          ));
        }
      },
    );
  }

  /// Dispatches an `OP_AI_CONTROL` RPC (`health_snapshot`, `discover_apps`, etc.)
  /// to a remote Host Agent over encrypted AEAD WS.
  Future<RemoteRpcResult<Map<String, dynamic>>> sendAiControl({
    required String targetIp,
    int port = kDefaultWsPort,
    required String secret,
    required Map<String, dynamic> payload,
    bool? useTls,
    String? tlsFingerprint,
    Duration timeout = const Duration(seconds: 10),
  }) {
    final String reqId = (payload['req_id'] ??
            'ai-${DateTime.now().microsecondsSinceEpoch}')
        .toString();
    final Map<String, dynamic> body = <String, dynamic>{
      ...payload,
      'req_id': reqId,
    };

    return run<Map<String, dynamic>>(
      targetHost: targetIp,
      port: port,
      secret: secret,
      useTls: useTls,
      tlsFingerprint: tlsFingerprint,
      timeout: timeout,
      onVaultReady: (sendEncrypted, _) {
        sendEncrypted(
          BinaryOpcode.aiControl,
          utf8.encode(jsonEncode(body)),
        );
      },
      onDecryptedFrame: (opcode, rxPayload, finish) {
        if (opcode == BinaryOpcode.aiControl) {
          try {
            final Object? obj =
                jsonDecode(utf8.decode(rxPayload, allowMalformed: true));
            if (obj is Map &&
                ((obj['req_id'] ?? '').toString().isEmpty ||
                    obj['req_id'] == reqId)) {
              final Map<String, dynamic> map = Map<String, dynamic>.from(obj);
              final bool ok = map['ok'] == true;
              finish(RemoteRpcResult<Map<String, dynamic>>(
                ok: ok,
                statusCode: ok ? HttpStatus.ok : HttpStatus.badGateway,
                data: map,
                error: ok ? null : (map['error'] ?? 'AI control failed').toString(),
              ));
            }
          } catch (_) {}
          return;
        }
        if (opcode == BinaryOpcode.error) {
          finish(RemoteRpcResult<Map<String, dynamic>>(
            ok: false,
            statusCode: HttpStatus.badGateway,
            error: utf8.decode(rxPayload, allowMalformed: true).trim(),
          ));
        }
      },
    );
  }
}
