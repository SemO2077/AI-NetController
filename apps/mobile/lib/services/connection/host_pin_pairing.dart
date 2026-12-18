import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;

import '../../protocol/binary_protocol.dart';
import '../../security/crypto_engine.dart';
import 'host_connection_models.dart';

String normalizeCertFingerprint(String raw) =>
    raw.replaceAll(':', '').replaceAll(' ', '').trim().toLowerCase();

String _certSha256(X509Certificate cert) =>
    crypto_pkg.sha256.convert(cert.der).toString().toLowerCase();

bool _constantTimeHexEq(String a, String b) {
  final ab = utf8.encode(a);
  final bb = utf8.encode(b);
  if (ab.length != bb.length) return false;
  int diff = 0;
  for (int i = 0; i < ab.length; i++) {
    diff |= ab[i] ^ bb[i];
  }
  return diff == 0;
}

/// Opens a `ws://` or `wss://` WebSocket with optional SHA-256 certificate pinning
/// and `TCP_NODELAY` enabled to eliminate Nagle delays on control/ACK frames.
Future<WebSocket> openHardenedWebSocket(
  Uri uri, {
  String? expectedCertFingerprint,
  void Function(String sha256Hex)? onObservedCertSha256,
  bool allowTofu = false,
  Duration timeout = const Duration(seconds: 6),
}) async {
  final HttpClient httpClient = HttpClient()..connectionTimeout = timeout;
  httpClient.connectionFactory =
      (Uri url, String? proxyHost, int? proxyPort) async {
    final int targetPort = url.hasPort
        ? url.port
        : ((url.scheme == 'https' || url.scheme == 'wss') ? 443 : 80);
    final String connectHost =
        (proxyHost != null && proxyHost.isNotEmpty) ? proxyHost : url.host;
    final int connectPort =
        (proxyHost != null && proxyHost.isNotEmpty && proxyPort != null)
            ? proxyPort
            : targetPort;
    Socket? resolvedSocket;
    bool cancelled = false;
    final Future<Socket> sockFuture = Socket.connect(
      connectHost,
      connectPort,
      timeout: timeout,
    ).then((Socket s) {
      if (cancelled) {
        try {
          s.destroy();
        } catch (_) {}
        throw const SocketException('Connection attempt cancelled');
      }
      resolvedSocket = s;
      try {
        s.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      return s;
    });
    return ConnectionTask.fromSocket(sockFuture, () {
      cancelled = true;
      try {
        resolvedSocket?.destroy();
      } catch (_) {}
    });
  };
  final String expectedFp = normalizeCertFingerprint(expectedCertFingerprint ?? '');
  if (uri.scheme == 'wss') {
    httpClient.badCertificateCallback =
        (X509Certificate cert, String host, int port) {
      final String actualFp = _certSha256(cert);
      onObservedCertSha256?.call(actualFp);
      if (expectedFp.length == 64) {
        return _constantTimeHexEq(actualFp, expectedFp);
      }
      // First-time explicit PIN pairing (TOFU): accept self-signed cert while
      // recording its SHA-256 fingerprint so the caller pins it immediately.
      if (allowTofu && expectedFp.isEmpty) {
        return true;
      }
      return false;
    };
  }
  bool connected = false;
  try {
    final ws = await WebSocket.connect(
      uri.toString(),
      customClient: httpClient,
      compression: CompressionOptions.compressionOff,
    ).timeout(timeout);
    ws.pingInterval = const Duration(seconds: 5);
    connected = true;
    return ws;
  } finally {
    httpClient.close(force: !connected);
  }
}

/// Probes whether an actual AI NetController daemon (emitting 16B `OP_AUTH`
/// challenge header `0xC5 0x71 0x06`) is listening on `[ip]:[port]`.
Future<bool> probeHostAgentEndpoint(
  String ip, {
  int port = 8765,
  bool useTls = false,
  Duration timeout = const Duration(milliseconds: 1000),
}) async {
  WebSocket? ws;
  final HttpClient client = HttpClient()..connectionTimeout = timeout;
  try {
    if (useTls) {
      client.badCertificateCallback = (_, _, _) => true;
    }
    final uri = Uri(scheme: useTls ? 'wss' : 'ws', host: ip, port: port);
    ws = await WebSocket.connect(uri.toString(), customClient: client)
        .timeout(timeout);
    final dynamic firstMsg = await ws.first.timeout(timeout);
    if (firstMsg is Uint8List || firstMsg is List<int>) {
      final bytes = firstMsg is Uint8List
          ? firstMsg
          : Uint8List.fromList(firstMsg as List<int>);
      final pkt = parsePacket(bytes);
      return pkt != null &&
          pkt.opcode == BinaryOpcode.auth &&
          pkt.payload.length == 16;
    }
    return false;
  } catch (_) {
    return false;
  } finally {
    try {
      await ws?.close();
    } catch (_) {}
    client.close(force: true);
  }
}

/// Performs X25519 + ChaCha20-Poly1305 encrypted PIN pairing (`PAIR_INIT` ->
/// `PAIR_CHALLENGE` -> `PAIR_FINISH` -> `PAIR_RESULT`) with X25519 keygen and
/// scalar multiplication executed off the UI isolate.
Future<PairingResult?> pairWithHostPinOffIsolate({
  required String ip,
  required String pin,
  int port = 8765,
  bool useTls = false,
  String? expectedCertFingerprint,
  String deviceName = 'AI NetController Mobile',
  Duration timeout = const Duration(seconds: 6),
}) async {
  final String cleanPin = pin.trim();
  final String cleanIp = ip.trim();
  if (cleanPin.isEmpty || cleanIp.isEmpty || port < 1 || port > 65535) {
    return null;
  }

  WebSocket? ws;
  StreamSubscription? sub;
  final Completer<PairingResult?> completer = Completer<PairingResult?>();
  String? observedFp;

  final kp = await generateX25519KeyPairOffIsolate();
  final Uint8List cliPriv = kp.privateKey;
  final Uint8List cliPub = kp.publicKey;
  final Uint8List cliNonce = Uint8List(kSaltSize);
  final Random rnd = Random.secure();
  for (int i = 0; i < kSaltSize; i++) {
    cliNonce[i] = rnd.nextInt(256);
  }
  Uint8List? pairKey;
  Uint8List? aad;

  try {
    final uri = Uri(scheme: useTls ? 'wss' : 'ws', host: cleanIp, port: port);
    ws = await openHardenedWebSocket(
      uri,
      expectedCertFingerprint: expectedCertFingerprint,
      onObservedCertSha256: (fp) => observedFp = fp,
      allowTofu: true,
      timeout: timeout,
    );

    sub = ws.listen(
      (dynamic message) async {
        if (completer.isCompleted || message is! String) return;
        try {
          final dynamic decoded = jsonDecode(message);
          if (decoded is! Map<String, dynamic>) return;
          final String event = (decoded['event'] ?? '').toString();

          if (event == 'PAIR_CHALLENGE') {
            if (pairKey != null) return;
            final Uint8List srvPub =
                base64Decode((decoded['host_pub'] ?? '').toString());
            final Uint8List srvNonce =
                base64Decode((decoded['host_nonce'] ?? '').toString());
            if (srvPub.length != 32 || srvNonce.length != 16) {
              completer.complete(null);
              return;
            }
            final derived = await derivePairingKeysOffIsolate(
              cliPriv: cliPriv,
              cliPub: cliPub,
              srvPub: srvPub,
              cliNonce: cliNonce,
              srvNonce: srvNonce,
            );
            zeroize(cliPriv);
            if (derived == null) {
              completer.complete(null);
              return;
            }
            pairKey = derived.pairKey;

            final List<int> prefix = utf8.encode('CST_PAIR_V1');
            final Uint8List aadBuf = Uint8List(
              prefix.length +
                  cliPub.length +
                  srvPub.length +
                  cliNonce.length +
                  srvNonce.length,
            );
            int pos = 0;
            aadBuf.setRange(pos, pos + prefix.length, prefix);
            pos += prefix.length;
            aadBuf.setRange(pos, pos + 32, cliPub);
            pos += 32;
            aadBuf.setRange(pos, pos + 32, srvPub);
            pos += 32;
            aadBuf.setRange(pos, pos + 16, cliNonce);
            pos += 16;
            aadBuf.setRange(pos, pos + 16, srvNonce);
            aad = aadBuf;

            final Uint8List clientNonce = Uint8List(kNonceSize);
            final Uint8List plain = Uint8List.fromList(
              utf8.encode(jsonEncode({'pin': cleanPin, 'device': deviceName})),
            );
            final Uint8List ctAndTag;
            try {
              ctAndTag = ChaCha20Poly1305.encrypt(
                pairKey!,
                clientNonce,
                plain,
                aad: aad,
              );
            } finally {
              zeroize(plain);
            }
            final Uint8List wrapped = Uint8List(kNonceSize + ctAndTag.length);
            wrapped.setRange(0, kNonceSize, clientNonce);
            wrapped.setRange(kNonceSize, wrapped.length, ctAndTag);

            ws?.add(jsonEncode({
              'action': 'PAIR_FINISH',
              'ciphertext': base64Encode(wrapped),
              'device': deviceName,
            }));
          } else if (event == 'PAIR_RESULT') {
            if (pairKey == null || aad == null) {
              completer.complete(null);
              return;
            }
            final Uint8List rawCt =
                base64Decode((decoded['ciphertext'] ?? '').toString());
            if (rawCt.length < kNonceSize + kTagSize) {
              completer.complete(null);
              return;
            }
            final Uint8List expectedNonce = Uint8List(kNonceSize);
            expectedNonce[11] = 1;
            final Uint8List gotNonce = Uint8List.sublistView(rawCt, 0, kNonceSize);
            if (!constantTimeEquals(gotNonce, expectedNonce)) {
              completer.complete(null);
              return;
            }
            final Uint8List? plain = ChaCha20Poly1305.decrypt(
              pairKey!,
              gotNonce,
              Uint8List.sublistView(rawCt, kNonceSize),
              aad: aad,
            );
            if (plain == null) {
              completer.complete(null);
              return;
            }
            final dynamic resMap;
            try {
              resMap = jsonDecode(utf8.decode(plain));
            } finally {
              zeroize(plain);
            }
            if (resMap is Map<String, dynamic> &&
                resMap['pairingToken'] is String) {
              final tok = (resMap['pairingToken'] as String).trim();
              if (tok.isNotEmpty) {
                completer.complete(PairingResult(
                  pairingToken: tok,
                  certFingerprint: observedFp ?? expectedCertFingerprint,
                ));
                return;
              }
            }
            completer.complete(null);
          } else if (event == 'ERROR') {
            completer.complete(null);
          }
        } catch (_) {
          if (!completer.isCompleted) completer.complete(null);
        }
      },
      onError: (_) {
        if (!completer.isCompleted) completer.complete(null);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(null);
      },
    );

    ws.add(jsonEncode({
      'action': 'PAIR_INIT',
      'client_pub': base64Encode(cliPub),
      'client_nonce': base64Encode(cliNonce),
      'device': deviceName,
    }));

    return await completer.future.timeout(timeout, onTimeout: () => null);
  } catch (_) {
    return null;
  } finally {
    zeroize(cliPriv);
    zeroize(cliNonce);
    if (pairKey != null) zeroize(pairKey!);
    if (aad != null) zeroize(aad!);
    await sub?.cancel();
    try {
      await ws?.close();
    } catch (_) {}
  }
}
