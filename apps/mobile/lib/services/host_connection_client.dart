import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../constants/version.dart';
import '../protocol/binary_protocol.dart';
import '../protocol/fragmentation_engine.dart';
import '../security/biometric_security_gate.dart';
import '../security/crypto_engine.dart';
import 'connection/host_connection_models.dart';
import 'connection/host_pin_pairing.dart';
import 'frame_decrypt_isolate.dart';

export 'connection/host_connection_models.dart'
    show HostConnectionPhase, HostConnectionSnapshot, PairingResult;

/// Hardened WebSocket + Mutual ECDH + ChaCha20-Poly1305 AEAD transport client
/// communicating with the host daemon over the canonical 12-byte binary frame
/// protocol (`0xC5 0x71`).
class HostConnectionClient {
  static const int kClientProtocolVersion = kProtocolVersion;
  static const int kMinSupportedHostProtocolVersion = 2;

  /// Live client app version populated at startup from `ApkUpdaterBridge.getAppIdentity()`.
  static String clientAppVersion = kAppVersion;

  final String hostIp;
  final int port;
  final String sharedSecret;
  final bool useTls;
  final String? certFingerprint;

  WebSocketChannel? _channel;
  StreamSubscription? _subscription;
  CryptoEngine? _crypto;
  FrameDecryptIsolate? _frameDecryptIsolate;
  int? _activeFusedDecoderId;
  Timer? _pingTimer;
  Timer? _watchdogTimer;
  Timer? _reconnectTimer;
  Completer<void>? _connectCompleter;
  Future<void> _shellQueue = Future<void>.value();

  bool _disposed = false;
  bool _manualDisconnect = false;
  bool _authRejected = false;
  bool _isConnecting = false;
  bool _isConnected = false;
  bool _isAuthenticated = false;
  bool _isVaultEstablished = false;
  bool _authChallengeResponded = false;
  bool _mutualInFlight = false;
  int _controlSeq = 0;
  int _reconnectAttempt = 0;
  int _connectionGeneration = 0;
  int? _latencyMs;
  String? _errorMessage;
  String? _errorHint;
  HostConnectionPhase _phase = HostConnectionPhase.disconnected;
  DateTime? _connectedSince;
  Uint8List? _lastFrame;
  DecryptedVideoFrame? _lastVideoFrame;
  int _lastFrameSeq = 0;
  DateTime _lastInboundAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _aeadDecryptErrors = 0;
  int _retainCount = 0;
  int _liveStreamCount = 0;
  final List<({Object owner, bool isFullscreen})> _liveStreamOwners =
      <({Object owner, bool isFullscreen})>[];
  final ValueNotifier<Object?> activeLiveStreamOwnerNotifier =
      ValueNotifier<Object?>(null);
  Map<String, dynamic> _hostStreamCaps = const <String, dynamic>{};
  String? _hostAppVersion;
  int? _hostProtocolVersion;
  int? _hostMinProtocolVersion;
  String? _hostMinCompatibleClient;
  List<String> _hostCapabilities = const <String>[];
  String? _versionSkewWarning;
  bool _isProtocolIncompatible = false;
  final ValueNotifier<int> frameKbPerSecNotifier = ValueNotifier<int>(0);
  final ListQueue<({int tsMs, int bytes})> _throughputSamples =
      ListQueue<({int tsMs, int bytes})>();
  int _throughputWindowBytes = 0;
  final Map<int, Stopwatch> _pendingPings = <int, Stopwatch>{};
  final Set<String> _inFlightHitlIds = <String>{};
  final Random _rnd = Random.secure();
  late PacketReassembler _reassembler;
  StreamSubscription<int>? _frameSyncSub;
  int _activeMonitorIndex = 1;
  List<Map<String, dynamic>> _lastMonitors = const <Map<String, dynamic>>[];

  // Pooled 120Hz outbound binary scratch buffers (zero steady-state allocations).
  final Uint8List _inputScratch6 = Uint8List(6);
  final Uint8List _ackScratch4 = Uint8List(4);
  final Uint8List _ackScratch12 = Uint8List(12);

  final StreamController<Uint8List> _frameCtrl =
      StreamController<Uint8List>.broadcast(sync: true);
  final StreamController<DecryptedVideoFrame> _videoFrameCtrl =
      StreamController<DecryptedVideoFrame>.broadcast(sync: true);
  final StreamController<Map<String, dynamic>> _telemetryCtrl =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<ShellResult> _shellCtrl =
      StreamController<ShellResult>.broadcast();
  final StreamController<ProtocolPacket> _fileAckCtrl =
      StreamController<ProtocolPacket>.broadcast();
  final StreamController<String> _clipCtrl =
      StreamController<String>.broadcast();
  final StreamController<String> _llmCtrl =
      StreamController<String>.broadcast();
  final StreamController<List<Map<String, dynamic>>> _displayEnumCtrl =
      StreamController<List<Map<String, dynamic>>>.broadcast();
  final StreamController<Map<String, dynamic>> _hitlRawCtrl =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _aiControlCtrl =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<Map<String, dynamic>> _updateTriggerCtrl =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<HostConnectionSnapshot> _stateCtrl =
      StreamController<HostConnectionSnapshot>.broadcast();

  HostConnectionClient({
    required this.hostIp,
    this.port = 8765,
    required this.sharedSecret,
    this.useTls = false,
    this.certFingerprint,
  }) {
    _initReassembler();
  }

  void _initReassembler() {
    _reassembler = PacketReassembler();
    _frameSyncSub = _reassembler.onFrameSyncRequested.listen((syncOpcode) {
      if (_isVaultEstablished) {
        sendEncrypted(syncOpcode, Uint8List(0));
      }
    });
  }

  void _resetReassembler({bool recreate = true}) {
    unawaited(_frameSyncSub?.cancel());
    _frameSyncSub = null;
    _reassembler.dispose();
    if (recreate && !_disposed) {
      _initReassembler();
    }
  }

  bool get isDisposed => _disposed;
  bool get isConnecting => _isConnecting;
  bool get isConnected => _isConnected;
  bool get isAuthenticated => _isAuthenticated;
  bool get isVaultEstablished => _isVaultEstablished;
  int? get latencyMs => _latencyMs;
  String? get errorMessage => _errorMessage;
  HostConnectionPhase get phase => _phase;
  int get reconnectAttempt => _reconnectAttempt;
  DateTime? get connectedSince => _connectedSince;
  String? get errorHint => _errorHint;
  int get activeMonitorIndex => _activeMonitorIndex;
  List<Map<String, dynamic>> get lastMonitors =>
      List<Map<String, dynamic>>.unmodifiable(_lastMonitors);
  Uint8List? get lastFrame => _lastFrame;
  DecryptedVideoFrame? get lastVideoFrame => _lastVideoFrame;
  int get lastFrameSeq => _lastFrameSeq;
  bool get hasActiveLiveStream => _liveStreamCount > 0;
  Map<String, dynamic> get hostStreamCaps =>
      Map<String, dynamic>.unmodifiable(_hostStreamCaps);
  String? get hostAppVersion => _hostAppVersion;
  int? get hostProtocolVersion => _hostProtocolVersion;
  int? get hostMinProtocolVersion => _hostMinProtocolVersion;
  String? get hostMinCompatibleClient => _hostMinCompatibleClient;
  List<String> get hostCapabilities =>
      List<String>.unmodifiable(_hostCapabilities);
  String? get versionSkewWarning => _versionSkewWarning;
  bool get isProtocolIncompatible => _isProtocolIncompatible;

  bool hasCapability(String capability) => _hostCapabilities.contains(capability);

  void acquireLiveStream() {
    _liveStreamCount++;
  }

  void releaseLiveStream() {
    if (_liveStreamCount > 0) {
      _liveStreamCount--;
    }
  }

  /// Registers [owner] as an active live stream consumer on this pooled client.
  /// Fullscreen owners always take precedence over inline consumers so a
  /// background inline widget can never preempt an active fullscreen stream.
  void claimLiveStreamOwner(Object owner, {bool isFullscreen = false}) {
    if (_disposed) return;
    _liveStreamOwners.removeWhere((e) => identical(e.owner, owner));
    if (isFullscreen) {
      _liveStreamOwners.add((owner: owner, isFullscreen: true));
    } else {
      final int firstFsIdx =
          _liveStreamOwners.indexWhere((e) => e.isFullscreen);
      if (firstFsIdx >= 0) {
        _liveStreamOwners.insert(
          firstFsIdx,
          (owner: owner, isFullscreen: false),
        );
      } else {
        _liveStreamOwners.add((owner: owner, isFullscreen: false));
      }
    }
    final Object? nextOwner =
        _liveStreamOwners.isNotEmpty ? _liveStreamOwners.last.owner : null;
    if (!identical(activeLiveStreamOwnerNotifier.value, nextOwner)) {
      activeLiveStreamOwnerNotifier.value = nextOwner;
    }
  }

  /// Releases [owner] and restores control to the previous live stream consumer,
  /// if one remains mounted.
  void releaseLiveStreamOwner(Object owner) {
    _liveStreamOwners.removeWhere((e) => identical(e.owner, owner));
    if (_disposed) return;
    final Object? nextOwner =
        _liveStreamOwners.isNotEmpty ? _liveStreamOwners.last.owner : null;
    if (!identical(activeLiveStreamOwnerNotifier.value, nextOwner)) {
      activeLiveStreamOwnerNotifier.value = nextOwner;
    }
  }

  /// True when [owner] is currently allowed to consume/ACK frames and bind
  /// the fused native decoder ID on this pooled client.
  bool isActiveLiveStreamOwner(Object owner) =>
      _liveStreamOwners.isEmpty ||
      identical(_liveStreamOwners.last.owner, owner);

  /// Binds an active native `MediaCodec` decoder ID to the fused decrypt
  /// pipeline so H.264/HEVC frames decode straight to GPU Surface in one hop.
  int? get activeFusedDecoderId => _activeFusedDecoderId;

  void setFusedDecoderId(int? decoderId) {
    _activeFusedDecoderId = decoderId;
    _frameDecryptIsolate?.setFusedDecoderId(decoderId);
  }

  /// Hint the decrypt isolate queue to preserve inter-frame packet ordering.
  void setInterFrameQueueMode(bool enabled) {
    _frameDecryptIsolate?.setInterFrameMode(enabled);
  }

  HostConnectionSnapshot get snapshot => HostConnectionSnapshot(
        isConnecting: _isConnecting,
        isConnected: _isConnected,
        isAuthenticated: _isAuthenticated,
        isVaultEstablished: _isVaultEstablished,
        latencyMs: _latencyMs,
        errorMessage: _errorMessage,
        phase: _phase,
        reconnectAttempt: _reconnectAttempt,
        connectedSince: _connectedSince,
        errorHint: _errorHint,
        hostAppVersion: _hostAppVersion,
        hostProtocolVersion: _hostProtocolVersion,
        hostCapabilities: List<String>.unmodifiable(_hostCapabilities),
        versionSkewWarning: _versionSkewWarning,
        isProtocolIncompatible: _isProtocolIncompatible,
      );

  Stream<Uint8List> get frameStream => _frameCtrl.stream;
  Stream<DecryptedVideoFrame> get videoFrameStream => _videoFrameCtrl.stream;
  Stream<Map<String, dynamic>> get telemetryStream => _telemetryCtrl.stream;
  Stream<ShellResult> get shellResultStream => _shellCtrl.stream;
  Stream<ProtocolPacket> get fileAckStream => _fileAckCtrl.stream;
  Stream<String> get clipboardStream => _clipCtrl.stream;
  Stream<String> get llmTokenStream => _llmCtrl.stream;

  /// Filtered `OP_LLM_STREAM` stream for legacy single-prompt `/api/generate`
  /// calls (`sendOllamaPrompt`), excluding JSON responses carrying a `req_id`
  /// for `chatOverHostRelay()` or `listHostRelayModels()`.
  Stream<String> get ollamaPromptStream => _llmCtrl.stream.where((chunk) {
        final trimmed = chunk.trimLeft();
        if (!trimmed.startsWith('{')) return true;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map<String, dynamic>) {
            final rid = decoded['req_id']?.toString() ?? '';
            if (rid.isNotEmpty) return false;
          }
        } catch (_) {}
        return true;
      });
  Stream<List<Map<String, dynamic>>> get displayEnumStream =>
      _displayEnumCtrl.stream;
  Stream<Map<String, dynamic>> get hitlChallengeStream => _hitlRawCtrl.stream;
  Stream<Map<String, dynamic>> get aiControlStream => _aiControlCtrl.stream;
  Stream<Map<String, dynamic>> get updateTriggerStream =>
      _updateTriggerCtrl.stream;
  Stream<HostConnectionSnapshot> get stateStream => _stateCtrl.stream;

  void _setError(String? message) {
    final String? clean =
        (message != null && message.trim().isNotEmpty) ? message.trim() : null;
    _errorMessage = clean;
    _errorHint = clean == null
        ? null
        : buildErrorHint(clean, port: port, useTls: useTls);
  }

  static String? buildErrorHint(
    String? errorMessage, {
    int port = 8765,
    bool useTls = false,
  }) =>
      buildConnectionErrorHint(errorMessage, port: port, useTls: useTls);

  static int computeReconnectDelayMs(
    int attemptIndex, {
    double jitterFactor = 1.0,
  }) =>
      computeConnectionReconnectDelayMs(attemptIndex, jitterFactor: jitterFactor);

  void _emitState() {
    if (!_stateCtrl.isClosed) {
      _stateCtrl.add(snapshot);
    }
  }

  int _nextControlSeq() => ++_controlSeq;

  static Future<WebSocket> openRawWebSocket(
    Uri uri, {
    String? expectedCertFingerprint,
    void Function(String sha256Hex)? onObservedCertSha256,
    Duration timeout = const Duration(seconds: 6),
  }) =>
      openHardenedWebSocket(
        uri,
        expectedCertFingerprint: expectedCertFingerprint,
        onObservedCertSha256: onObservedCertSha256,
        timeout: timeout,
      );

  static Future<bool> probeHostAgent(
    String ip, {
    int port = 8765,
    bool useTls = false,
    Duration timeout = const Duration(milliseconds: 1000),
  }) =>
      probeHostAgentEndpoint(ip, port: port, useTls: useTls, timeout: timeout);

  static Future<PairingResult?> pairWithHostPin({
    required String ip,
    required String pin,
    int port = 8765,
    bool useTls = false,
    String? expectedCertFingerprint,
    String deviceName = 'AI NetController Mobile',
    Duration timeout = const Duration(seconds: 6),
  }) =>
      pairWithHostPinOffIsolate(
        ip: ip,
        pin: pin,
        port: port,
        useTls: useTls,
        expectedCertFingerprint: expectedCertFingerprint,
        deviceName: deviceName,
        timeout: timeout,
      );

  Future<void> reconnectNow({
    Duration timeout = const Duration(seconds: 7),
  }) {
    if (_disposed) {
      return Future<void>.error(
        StateError('HostConnectionClient has been disposed'),
      );
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;
    _manualDisconnect = false;
    _authRejected = false;
    final pendingCompleter = _connectCompleter;
    _connectCompleter = null;
    _cleanupTransportOnly();
    _setError(null);
    if (pendingCompleter != null && !pendingCompleter.isCompleted) {
      pendingCompleter.completeError(
        StateError('Reconnect requested by client.'),
      );
    }
    return ensureConnected(timeout: timeout);
  }

  void notifyAppResumed() {
    if (_disposed) return;
    if (_isConnected &&
        _isVaultEstablished &&
        _crypto != null &&
        _channel != null) {
      if (DateTime.now().difference(_lastInboundAt).inSeconds >= 8) {
        _lastInboundAt = DateTime.now().subtract(const Duration(seconds: 8));
      }
      if (!_sendPingNow()) {
        unawaited(reconnectNow().catchError((_) {}));
      }
      return;
    }
    if (!_manualDisconnect &&
        !_authRejected &&
        !_isConnecting &&
        sharedSecret.trim().isNotEmpty) {
      unawaited(reconnectNow().catchError((_) {}));
    }
  }

  Future<void> ensureConnected({
    Duration timeout = const Duration(seconds: 7),
  }) async {
    if (_disposed) {
      throw StateError('HostConnectionClient has been disposed');
    }
    if (_isConnected && _isAuthenticated && _isVaultEstablished) {
      return;
    }
    if (_connectCompleter != null && !_connectCompleter!.isCompleted) {
      return _connectCompleter!.future.timeout(timeout);
    }

    _manualDisconnect = false;
    _authRejected = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    final String secret = sharedSecret.trim();
    if (secret.isEmpty) {
      _authRejected = true;
      _cleanupTransportOnly();
      _setError('Pairing secret required before connecting to host.');
      _phase = HostConnectionPhase.authFailed;
      _emitState();
      throw StateError(_errorMessage!);
    }

    final Completer<void> completer = Completer<void>();
    unawaited(completer.future.catchError((_) {}));
    _connectCompleter = completer;

    _cleanupTransportOnly();
    final int gen = _connectionGeneration;
    _isConnecting = true;
    _phase = _reconnectAttempt > 0
        ? HostConnectionPhase.reconnecting
        : HostConnectionPhase.connecting;
    _setError(null);
    _emitState();

    Timer? handshakeTimer;
    try {
      final uri = Uri(scheme: useTls ? 'wss' : 'ws', host: hostIp, port: port);
      final ws = await openRawWebSocket(
        uri,
        expectedCertFingerprint: certFingerprint,
        timeout: timeout,
      );
      if (_disposed ||
          _manualDisconnect ||
          gen != _connectionGeneration ||
          _connectCompleter != completer ||
          completer.isCompleted) {
        unawaited(ws.close().catchError((_) {}));
        if (!completer.isCompleted) {
          completer.completeError(
            StateError('Connection aborted before handshake'),
          );
        }
        return await completer.future;
      }

      ws.pingInterval = const Duration(seconds: 5);
      _channel = IOWebSocketChannel(ws);
      _lastInboundAt = DateTime.now();
      _phase = HostConnectionPhase.authenticating;
      _emitState();

      handshakeTimer = Timer(timeout, () {
        if (!_disposed &&
            gen == _connectionGeneration &&
            !completer.isCompleted) {
          _handleDisconnect(
            'Vault handshake timed out ($hostIp:$port)',
            completer,
            errorOverride: TimeoutException('Handshake timeout with $hostIp:$port'),
          );
        }
      });

      _subscription = _channel!.stream.listen(
        (dynamic message) {
          if (gen != _connectionGeneration || _disposed) return;
          _handleIncoming(message, secret, completer, gen);
        },
        onError: (Object err) {
          if (gen != _connectionGeneration || _disposed) return;
          _handleDisconnect('Socket connection error: $err', completer);
        },
        onDone: () {
          if (gen != _connectionGeneration || _disposed) return;
          _handleDisconnect('Connection closed by host.', completer);
        },
      );

      return await completer.future;
    } catch (e) {
      if (_connectCompleter == completer) {
        _connectCompleter = null;
      }
      final bool staleAttempt = gen != _connectionGeneration;
      final bool handledByDisconnect = completer.isCompleted;
      if (!handledByDisconnect) {
        if (!staleAttempt) {
          _cleanupTransportOnly();
          if (!_manualDisconnect) {
            _setError('Failed to connect: $e');
            if (!_disposed && !_authRejected) {
              _scheduleReconnect();
            } else {
              _phase = _authRejected
                  ? HostConnectionPhase.authFailed
                  : HostConnectionPhase.disconnected;
              _emitState();
            }
          } else {
            _phase = HostConnectionPhase.disconnected;
            _emitState();
          }
        }
        completer.completeError(e);
      } else if (!staleAttempt &&
          !_disposed &&
          !_manualDisconnect &&
          !_authRejected &&
          !(_reconnectTimer?.isActive ?? false)) {
        _scheduleReconnect();
      }
      return completer.future;
    } finally {
      handshakeTimer?.cancel();
    }
  }

  Future<void> _beginMutualHandshakeOffIsolate(
    String secret,
    int gen,
    Completer<void>? connectCompleter,
  ) async {
    try {
      final CryptoEngine engine = await CryptoEngine.createAsync(
        preSharedKey: secret,
      );
      if (_disposed || gen != _connectionGeneration || _channel == null) {
        engine.dispose();
        return;
      }
      _crypto?.dispose();
      _crypto = engine;
      _channel?.sink.add(packPacket(
        BinaryOpcode.auth,
        engine.buildMutualInitPayload(),
        seq: _nextControlSeq(),
      ));
    } catch (e) {
      if (!_disposed && gen == _connectionGeneration) {
        _handleDisconnect('X25519 keygen error: $e', connectCompleter);
      }
    }
  }

  Future<void> _completeMutualChallengeOffIsolate(
    Uint8List payload,
    int gen,
    Completer<void>? connectCompleter,
  ) async {
    final CryptoEngine? crypto = _crypto;
    if (crypto == null) return;
    final Uint8List? hsResp =
        await crypto.processMutualHostChallengeAsync(payload);
    if (_disposed || gen != _connectionGeneration) return;
    if (hsResp == null) {
      _authRejected = true;
      _handleDisconnect(
        'Host mutual cryptographic proof verification failed!',
        connectCompleter,
      );
      return;
    }
    _channel?.sink.add(packPacket(
      BinaryOpcode.auth,
      hsResp,
      seq: _nextControlSeq(),
    ));
  }

  void _handleIncoming(
    dynamic message,
    String secret,
    Completer<void>? connectCompleter,
    int gen,
  ) {
    if (_disposed) return;
    _lastInboundAt = DateTime.now();

    if (message is! Uint8List && message is! List<int>) {
      if (_isVaultEstablished) {
        _setError('Rejected unencrypted control frame after AEAD vault lock.');
        _emitState();
      }
      return;
    }

    final Uint8List raw = message is Uint8List
        ? message
        : Uint8List.fromList(message as List<int>);
    final ProtocolPacket? packet = parsePacket(raw);
    if (packet == null) return;

    // 1. Pre-Vault OP_AUTH & Mutual ECDH Handshake (off UI isolate)
    if (!_isVaultEstablished) {
      if (packet.opcode == BinaryOpcode.auth) {
        final String statusStr =
            utf8.decode(packet.payload, allowMalformed: true).trim();
        if (!_isAuthenticated &&
            (statusStr == 'OK_AUTHENTICATED' || statusStr == 'AUTH_OK')) {
          _isAuthenticated = true;
          _isConnected = true;
          _phase = HostConnectionPhase.securingVault;
          _emitState();

          if (!_mutualInFlight) {
            _mutualInFlight = true;
            unawaited(
              _beginMutualHandshakeOffIsolate(secret, gen, connectCompleter),
            );
          }
        } else if (!_isAuthenticated &&
            !_authChallengeResponded &&
            packet.payload.length == 16) {
          _authChallengeResponded = true;
          if (_phase != HostConnectionPhase.authenticating) {
            _phase = HostConnectionPhase.authenticating;
            _emitState();
          }
          final Uint8List secretBytes = utf8.encode(secret);
          final List<int> digestBytes;
          try {
            final hmacSha256 = crypto_pkg.Hmac(crypto_pkg.sha256, secretBytes);
            digestBytes = hmacSha256.convert(packet.payload).bytes;
          } finally {
            zeroize(secretBytes);
          }
          _channel?.sink.add(packPacket(
            BinaryOpcode.auth,
            digestBytes,
            seq: _nextControlSeq(),
          ));
        } else if (_isAuthenticated &&
            (packet.flags & ProtocolFlags.compressed) != 0 &&
            (packet.payload.length == 91 || packet.payload.length == 59)) {
          if (packet.payload.length != 91) {
            _authRejected = true;
            _handleDisconnect(
              'Host mutual cryptographic proof missing (downgrade rejected)!',
              connectCompleter,
            );
            return;
          }
          unawaited(
            _completeMutualChallengeOffIsolate(
              packet.payload,
              gen,
              connectCompleter,
            ),
          );
        } else if (_isAuthenticated && statusStr == 'OK_ECDH_VAULT') {
          _isVaultEstablished = true;
          _isConnecting = false;
          _reconnectAttempt = 0;
          _aeadDecryptErrors = 0;
          _connectedSince = DateTime.now();
          _phase = HostConnectionPhase.connected;
          _setError(null);
          _spinUpFrameDecryptIsolate();
          _startTimers();
          _sendPingNow();
          if (!hasActiveLiveStream) {
            requestKeyframe();
          }
          requestDisplayEnum();
          _emitState();
          if (connectCompleter != null && !connectCompleter.isCompleted) {
            if (_connectCompleter == connectCompleter) {
              _connectCompleter = null;
            }
            connectCompleter.complete();
          }
        } else if (statusStr.isNotEmpty) {
          _authRejected = true;
          _handleDisconnect('Auth rejected: $statusStr', connectCompleter);
        }
      } else if (packet.opcode == BinaryOpcode.error) {
        final err = utf8.decode(packet.payload, allowMalformed: true).trim();
        _authRejected = true;
        _handleDisconnect(
          err.isNotEmpty ? err : 'Host authentication failed',
          connectCompleter,
        );
      }
      return;
    }

    // 2. Strict Post-Vault AEAD Gate (Zero Plaintext Tolerance)
    if ((packet.flags & ProtocolFlags.encrypted) == 0) {
      _aeadDecryptErrors++;
      _setError(
        'Anti-downgrade guard: dropped unencrypted frame (op 0x${packet.opcode.toRadixString(16)})',
      );
      _emitState();
      if (_aeadDecryptErrors >= 3) {
        _handleDisconnect('Repeated unencrypted downgrade frames', connectCompleter);
      }
      return;
    }

    // 2a. Route ALL encrypted OP_FRAME (unfragmented & fragmented) through the persistent decrypt pipeline
    if (packet.opcode == BinaryOpcode.frame && _frameDecryptIsolate != null) {
      if (packet.payload.length < kNonceSize + kTagSize ||
          raw.length < kHeaderSize + kNonceSize + kTagSize) {
        _recordAeadError(connectCompleter);
        return;
      }
      final int epoch = (raw[kHeaderSize] << 24) |
          (raw[kHeaderSize + 1] << 16) |
          (raw[kHeaderSize + 2] << 8) |
          raw[kHeaderSize + 3];
      final int nonceSeq = (raw[kHeaderSize + 4] << 56) |
          (raw[kHeaderSize + 5] << 48) |
          (raw[kHeaderSize + 6] << 40) |
          (raw[kHeaderSize + 7] << 32) |
          (raw[kHeaderSize + 8] << 24) |
          (raw[kHeaderSize + 9] << 16) |
          (raw[kHeaderSize + 10] << 8) |
          raw[kHeaderSize + 11];
      if (epoch != 0 || !(_crypto?.canAcceptInboundSeq(nonceSeq) ?? false)) {
        _recordAeadError(connectCompleter);
        return;
      }
      _frameDecryptIsolate!.enqueueEncryptedFrame(raw, packet.seq);
      return;
    }

    final Uint8List? plaintext = _crypto?.decryptWirePacket(raw);
    if (plaintext == null) {
      _recordAeadError(connectCompleter);
      return;
    }
    _aeadDecryptErrors = 0;

    // 2b. Reassemble fragmented payloads transparently before dispatching
    int dispatchOpcode = packet.opcode;
    int dispatchSeq = packet.seq;
    int dispatchFlags = packet.flags;
    Uint8List dispatchPayload = plaintext;
    if ((packet.flags & ProtocolFlags.isFragmented) != 0) {
      final ProtocolPacket? completed = _reassembler.ingestPacket(
        packet.opcode,
        packet.flags & ~ProtocolFlags.encrypted,
        packet.seq,
        plaintext,
      );
      if (completed == null) return;
      dispatchOpcode = completed.opcode;
      dispatchSeq = completed.seq;
      dispatchFlags = completed.flags;
      dispatchPayload = completed.payload;
    }

    // 3. Dispatch Authenticated & Decrypted Payload
    switch (dispatchOpcode) {
      case BinaryOpcode.ping:
        final sw = _pendingPings.remove(dispatchSeq);
        if (sw != null) {
          sw.stop();
          _latencyMs = sw.elapsedMilliseconds;
          _emitState();
        }
        break;
      case BinaryOpcode.frame:
        final ParsedFramePayload? parsed =
            (dispatchFlags & ProtocolFlags.frameMeta) != 0
                ? parseFrameEnvelopePayload(dispatchPayload)
                : null;
        if ((dispatchFlags & ProtocolFlags.frameMeta) != 0 && parsed == null) {
          sendFrameAckV2(dispatchSeq, droppedDelta: 1);
          requestKeyframe();
        } else {
          _deliverVideoFrameObject(
            DecryptedVideoFrame(
              seq: dispatchSeq,
              outerFlags: dispatchFlags,
              plaintext: dispatchPayload,
              parsed: parsed,
            ),
          );
        }
        break;
      case BinaryOpcode.telemetry:
        try {
          final decoded =
              jsonDecode(utf8.decode(dispatchPayload, allowMalformed: true));
          if (decoded is Map<String, dynamic>) {
            _updateHostProtocolMetadata(decoded);
            if (!_telemetryCtrl.isClosed) {
              _telemetryCtrl.add(decoded);
            }
          }
        } catch (_) {}
        break;
      case BinaryOpcode.hello:
        try {
          final decoded =
              jsonDecode(utf8.decode(dispatchPayload, allowMalformed: true));
          if (decoded is Map<String, dynamic>) {
            _updateHostProtocolMetadata(decoded);
          }
        } catch (_) {}
        break;
      case BinaryOpcode.updateTrigger:
        try {
          final decoded =
              jsonDecode(utf8.decode(dispatchPayload, allowMalformed: true));
          if (decoded is Map<String, dynamic> && !_updateTriggerCtrl.isClosed) {
            _updateTriggerCtrl.add(decoded);
          }
        } catch (_) {}
        break;
      case BinaryOpcode.shell:
        try {
          final rawStr = utf8.decode(dispatchPayload, allowMalformed: true);
          final parsed = jsonDecode(rawStr);
          if (parsed is Map<String, dynamic> && !_shellCtrl.isClosed) {
            _shellCtrl.add(ShellResult.fromJson(parsed));
          }
        } catch (_) {}
        break;
      case BinaryOpcode.hitl:
        try {
          final decoded =
              jsonDecode(utf8.decode(dispatchPayload, allowMalformed: true));
          if (decoded is Map<String, dynamic> && !_hitlRawCtrl.isClosed) {
            _hitlRawCtrl.add(decoded);
          }
        } catch (_) {}
        break;
      case BinaryOpcode.clip:
        final text = utf8.decode(dispatchPayload, allowMalformed: true);
        if (!_clipCtrl.isClosed) _clipCtrl.add(text);
        break;
      case BinaryOpcode.llmStream:
        final chunk = utf8.decode(dispatchPayload, allowMalformed: true);
        if (!_llmCtrl.isClosed) _llmCtrl.add(chunk);
        break;
      case BinaryOpcode.displayEnum:
        try {
          final decoded =
              jsonDecode(utf8.decode(dispatchPayload, allowMalformed: true));
          if (decoded is Map<String, dynamic>) {
            final active = (decoded['active'] as num?)?.toInt();
            if (active != null && active > 0) {
              _activeMonitorIndex = active;
            }
            if (decoded['monitors'] is List) {
              final mons = (decoded['monitors'] as List)
                  .whereType<Map>()
                  .map((m) => Map<String, dynamic>.from(m))
                  .toList(growable: false);
              _lastMonitors = mons;
              if (!_displayEnumCtrl.isClosed) _displayEnumCtrl.add(mons);
            }
          }
        } catch (_) {}
        break;
      case BinaryOpcode.fileTransfer:
        if (!_fileAckCtrl.isClosed) {
          _fileAckCtrl.add(ProtocolPacket(
            opcode: dispatchOpcode,
            flags: dispatchFlags,
            seq: dispatchSeq,
            payload: dispatchPayload,
          ));
        }
        break;
      case BinaryOpcode.aiControl:
        try {
          final decoded =
              jsonDecode(utf8.decode(dispatchPayload, allowMalformed: true));
          if (decoded is Map<String, dynamic> && !_aiControlCtrl.isClosed) {
            _aiControlCtrl.add(decoded);
          }
        } catch (_) {}
        break;
      case BinaryOpcode.error:
        final err = utf8.decode(dispatchPayload, allowMalformed: true).trim();
        if (err.isNotEmpty) {
          _setError(err);
          _emitState();
        }
        break;
    }
  }

  void _spinUpFrameDecryptIsolate() {
    _frameDecryptIsolate?.dispose();
    _frameDecryptIsolate = null;
    final Uint8List? recvKeyCopy = _crypto?.copyRecvKeyForIsolate();
    if (recvKeyCopy == null) return;

    final int activeGen = _connectionGeneration;
    try {
      final iso = FrameDecryptIsolate(
        recvKey: recvKeyCopy,
        commitInboundNonce: (int nonceSeq) {
          if (_disposed ||
              activeGen != _connectionGeneration ||
              !_isVaultEstablished) {
            return false;
          }
          final bool committed =
              nonceSeq > 0 && (_crypto?.commitInboundSeq(nonceSeq) ?? false);
          if (!committed) {
            _recordAeadError(null);
          }
          return committed;
        },
        onFrameReady: (DecryptedVideoFrame frame) {
          if (_disposed ||
              activeGen != _connectionGeneration ||
              !_isVaultEstablished) {
            return;
          }
          _aeadDecryptErrors = 0;
          _deliverVideoFrameObject(frame);
        },
        onFrameDropped: (int droppedSeq) {
          if (_disposed ||
              activeGen != _connectionGeneration ||
              !_isVaultEstablished) {
            return;
          }
          sendFrameAckV2(droppedSeq, queueDepth: 1, droppedDelta: 1);
          final bool interFrame = _activeFusedDecoderId != null ||
              (_lastVideoFrame?.codec == FrameCodec.h264AnnexB) ||
              (_lastVideoFrame?.codec == FrameCodec.hevcAnnexB) ||
              (_lastVideoFrame?.isDirtyRects ?? false);
          if (interFrame) {
            requestKeyframe();
          }
        },
        onDecryptError: (int seq, String reason) {
          if (_disposed ||
              activeGen != _connectionGeneration ||
              !_isVaultEstablished) {
            return;
          }
          if (reason == 'jpeg' || reason == 'envelope') {
            sendFrameAckV2(seq, droppedDelta: 1);
            requestKeyframe();
          } else {
            _recordAeadError(null);
          }
        },
        onFrameSyncRequested: (int syncOpcode) {
          if (_disposed ||
              activeGen != _connectionGeneration ||
              !_isVaultEstablished) {
            return;
          }
          sendEncrypted(syncOpcode, Uint8List(0));
        },
      );
      if (_activeFusedDecoderId != null) {
        iso.setFusedDecoderId(_activeFusedDecoderId);
      }
      _frameDecryptIsolate = iso;
    } finally {
      zeroize(recvKeyCopy);
    }
  }

  void _recordAeadError(Completer<void>? connectCompleter) {
    _aeadDecryptErrors++;
    _setError('AEAD tag or replay check failed on host frame.');
    _emitState();
    if (_aeadDecryptErrors >= 5) {
      _handleDisconnect('Persistent AEAD verification failure', connectCompleter);
    }
  }

  void _deliverVideoFrameObject(DecryptedVideoFrame frame) {
    _lastFrameSeq = frame.seq;
    _lastVideoFrame = frame;
    _recordFrameThroughputBytes(frame.telemetryByteCount);
    final Uint8List? stillBytes = frame.fullStillImageBytes;
    if (stillBytes != null) {
      _lastFrame = stillBytes;
    }
    if (!_videoFrameCtrl.isClosed) {
      _videoFrameCtrl.add(frame);
    }
    if (stillBytes != null && !_frameCtrl.isClosed) {
      _frameCtrl.add(stillBytes);
    }
  }

  void _pruneFrameThroughput(int nowMs) {
    final int cutoffMs = nowMs - 1000;
    while (_throughputSamples.isNotEmpty &&
        _throughputSamples.first.tsMs < cutoffMs) {
      _throughputWindowBytes -= _throughputSamples.removeFirst().bytes;
    }
    if (_throughputWindowBytes < 0) {
      _throughputWindowBytes = 0;
    }
    final int kbPerSec = (_throughputWindowBytes / 1024).round();
    if (!_disposed && frameKbPerSecNotifier.value != kbPerSec) {
      frameKbPerSecNotifier.value = kbPerSec;
    }
  }

  void _recordFrameThroughputBytes(int bytes) {
    if (_disposed) return;
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    _throughputSamples.add((tsMs: nowMs, bytes: bytes));
    _throughputWindowBytes += bytes;
    _pruneFrameThroughput(nowMs);
  }

  void _resetFrameThroughput() {
    _throughputSamples.clear();
    _throughputWindowBytes = 0;
    if (!_disposed && frameKbPerSecNotifier.value != 0) {
      frameKbPerSecNotifier.value = 0;
    }
  }

  /// Encrypts a canonical 12-byte wire frame using the active AEAD vault session.
  Uint8List encryptFrame(int opcode, Uint8List plaintext, {int? seq}) {
    if (_disposed || !_isVaultEstablished || _crypto == null) {
      throw StateError('AEAD vault session is not established.');
    }
    return _crypto!.encryptWirePacket(opcode, plaintext, forcedSeq: seq);
  }

  /// Sends an already-encrypted canonical wire frame produced by [encryptFrame].
  bool sendRawEncryptedPacket(Uint8List encryptedFrame) {
    if (_disposed ||
        _channel == null ||
        !_isConnected ||
        !_isVaultEstablished) {
      return false;
    }
    try {
      _channel!.sink.add(encryptedFrame);
      return true;
    } catch (e) {
      _setError('Encrypted transmit error: $e');
      _emitState();
      return false;
    }
  }

  /// Encrypts and dispatches a canonical 12-byte wire frame over the AEAD vault.
  bool sendEncrypted(int opcode, Uint8List plaintext, {int? seq}) =>
      sendEncryptedWithSeq(opcode, plaintext, seq: seq) != null;

  /// Encrypts and dispatches a canonical 12-byte wire frame over the AEAD vault,
  /// returning the assigned 32-bit sequence number on success or `null` on failure.
  int? sendEncryptedWithSeq(int opcode, Uint8List plaintext, {int? seq}) {
    if (_disposed ||
        _channel == null ||
        !_isConnected ||
        !_isVaultEstablished ||
        _crypto == null) {
      return null;
    }
    try {
      final Uint8List framed = _crypto!.encryptWirePacket(
        opcode,
        plaintext,
        forcedSeq: seq,
      );
      final int assignedSeq =
          (framed[4] << 24) | (framed[5] << 16) | (framed[6] << 8) | framed[7];
      _channel!.sink.add(framed);
      return assignedSeq;
    } catch (e) {
      _setError('Encrypted transmit error: $e');
      _emitState();
      return null;
    }
  }

  static int _encodeNormalizedCoord(double value) {
    if (value.isNaN) return 0;
    return (value.clamp(0.0, 1.0) * 65535).round().clamp(0, 65535);
  }

  static void _writeAbsMoveInto(Uint8List dst, double nx, double ny) {
    final int x = _encodeNormalizedCoord(nx);
    final int y = _encodeNormalizedCoord(ny);
    dst[0] = 4;
    dst[1] = (x >> 8) & 0xFF;
    dst[2] = x & 0xFF;
    dst[3] = (y >> 8) & 0xFF;
    dst[4] = y & 0xFF;
    dst[5] = 0;
  }

  static void _writeAbsClickInto(
    Uint8List dst,
    double nx,
    double ny,
    int buttonCode,
  ) {
    final int x = _encodeNormalizedCoord(nx);
    final int y = _encodeNormalizedCoord(ny);
    dst[0] = 5;
    dst[1] = (x >> 8) & 0xFF;
    dst[2] = x & 0xFF;
    dst[3] = (y >> 8) & 0xFF;
    dst[4] = y & 0xFF;
    dst[5] = buttonCode.clamp(1, 4);
  }

  static void _writeAbsButtonInto(
    Uint8List dst,
    double nx,
    double ny,
    int actionCode,
  ) {
    final int x = _encodeNormalizedCoord(nx);
    final int y = _encodeNormalizedCoord(ny);
    dst[0] = 6;
    dst[1] = (x >> 8) & 0xFF;
    dst[2] = x & 0xFF;
    dst[3] = (y >> 8) & 0xFF;
    dst[4] = y & 0xFF;
    dst[5] = actionCode.clamp(1, 6);
  }

  static void _writeScroll2DInto(Uint8List dst, int dx, int dy) {
    final int cdx = dx.clamp(-5000, 5000);
    final int cdy = dy.clamp(-5000, 5000);
    dst[0] = 7;
    dst[1] = (cdx >> 8) & 0xFF;
    dst[2] = cdx & 0xFF;
    dst[3] = (cdy >> 8) & 0xFF;
    dst[4] = cdy & 0xFF;
    dst[5] = 0;
  }

  /// Encodes a 6-byte `!BHHB` absolute cursor move payload (`type = 4`).
  static Uint8List encodeAbsoluteMouseMove(double nx, double ny) {
    final Uint8List buf = Uint8List(6);
    _writeAbsMoveInto(buf, nx, ny);
    return buf;
  }

  /// Encodes a 6-byte `!BHHB` absolute click payload (`type = 5`).
  static Uint8List encodeAbsoluteMouseClick(
    double nx,
    double ny, {
    int buttonCode = 1,
  }) {
    final Uint8List buf = Uint8List(6);
    _writeAbsClickInto(buf, nx, ny, buttonCode);
    return buf;
  }

  /// Encodes a 6-byte `!BHHB` absolute mouse button down/up payload (`type = 6`).
  static Uint8List encodeAbsoluteMouseButton(
    double nx,
    double ny, {
    required int actionCode,
  }) {
    final Uint8List buf = Uint8List(6);
    _writeAbsButtonInto(buf, nx, ny, actionCode);
    return buf;
  }

  /// Encodes a 6-byte `!BhhB` 2D scroll payload (`type = 7`).
  static Uint8List encodeScroll2D(int dx, int dy) {
    final Uint8List buf = Uint8List(6);
    _writeScroll2DInto(buf, dx, dy);
    return buf;
  }

  /// Moves the PC cursor directly to normalized monitor coordinates `(nx, ny)` in `[0.0, 1.0]`
  /// using the pooled 6-byte outbound scratch buffer (zero per-event allocation).
  bool sendAbsoluteMouseMove(double nx, double ny) {
    _writeAbsMoveInto(_inputScratch6, nx, ny);
    return sendEncrypted(BinaryOpcode.input, _inputScratch6);
  }

  /// Moves and clicks at normalized coordinates `(nx, ny)` (`buttonCode`: 1=left, 2=right, 3=middle, 4=double).
  bool sendAbsoluteMouseClick(double nx, double ny, {int buttonCode = 1}) {
    _writeAbsClickInto(_inputScratch6, nx, ny, buttonCode);
    return sendEncrypted(BinaryOpcode.input, _inputScratch6);
  }

  /// Sends mouse button down/up at normalized coordinates `(nx, ny)`.
  bool sendAbsoluteMouseButton(
    double nx,
    double ny, {
    required int actionCode,
  }) {
    _writeAbsButtonInto(_inputScratch6, nx, ny, actionCode);
    return sendEncrypted(BinaryOpcode.input, _inputScratch6);
  }

  /// Sends a 2D scroll delta (`dx` horizontal, `dy` vertical), clamped to `[-5000, 5000]`.
  bool sendScroll2D(int dx, int dy) {
    _writeScroll2DInto(_inputScratch6, dx, dy);
    return sendEncrypted(BinaryOpcode.input, _inputScratch6);
  }

  /// Sends a pooled 6-byte relative mouse move/click binary packet (`type = 1..2`).
  bool sendLegacyBinaryInput(int eventType, int dx, int dy, int btnCode) {
    final int clampedDx = dx.clamp(-5000, 5000);
    final int clampedDy = dy.clamp(-5000, 5000);
    _inputScratch6[0] = eventType & 0xFF;
    _inputScratch6[1] = (clampedDx >> 8) & 0xFF;
    _inputScratch6[2] = clampedDx & 0xFF;
    _inputScratch6[3] = (clampedDy >> 8) & 0xFF;
    _inputScratch6[4] = clampedDy & 0xFF;
    _inputScratch6[5] = btnCode & 0xFF;
    return sendEncrypted(BinaryOpcode.input, _inputScratch6);
  }

  /// Sends a legacy 4-byte Client Frame Decode ACK (`0x0E`) using a pooled buffer.
  bool sendFrameAck(int frameSeq) {
    _ackScratch4[0] = (frameSeq >>> 24) & 0xFF;
    _ackScratch4[1] = (frameSeq >>> 16) & 0xFF;
    _ackScratch4[2] = (frameSeq >>> 8) & 0xFF;
    _ackScratch4[3] = frameSeq & 0xFF;
    return sendEncrypted(BinaryOpcode.frameAck, _ackScratch4);
  }

  /// Sends an extended 12-byte Protocol v2 Client Frame Decode ACK (`0x0E`, `!IIHH`)
  /// using a pooled 12-byte scratch buffer (zero steady-state allocations).
  bool sendFrameAckV2(
    int frameSeq, {
    int decodeTimeUs = 0,
    int queueDepth = 0,
    int droppedDelta = 0,
  }) {
    final int s = frameSeq & 0xFFFFFFFF;
    final int dec = decodeTimeUs.clamp(0, 0xFFFFFFFF);
    final int q = queueDepth.clamp(0, 65535);
    final int drop = droppedDelta.clamp(0, 65535);
    final ByteData bd = ByteData.sublistView(_ackScratch12);
    bd.setUint32(0, s, Endian.big);
    bd.setUint32(4, dec, Endian.big);
    bd.setUint16(8, q, Endian.big);
    bd.setUint16(10, drop, Endian.big);
    return sendEncrypted(BinaryOpcode.frameAck, _ackScratch12);
  }

  bool sendViewportConfig({
    required int width,
    required int height,
    required int quality,
    required int fps,
    bool frameAck = true,
    bool streamEnabled = true,
    int? maxWidth,
    int? maxHeight,
    List<String>? codecs,
    String? codecPreference,
    String chroma = 'auto',
    String qualityMode = 'balanced',
    bool frameEnvelope = true,
    bool dirtyRects = true,
  }) {
    final Map<String, dynamic> payload = <String, dynamic>{
      'stream_enabled': streamEnabled,
      'width': width.clamp(160, 7680),
      'height': height.clamp(90, 4320),
      'quality': quality.clamp(10, 100),
      'fps': fps.clamp(5, 120),
      'frame_ack': frameAck,
      'cap_v': 2,
      'frame_envelope': frameEnvelope,
      'dirty_rects': dirtyRects,
      'codecs': codecs ?? const <String>['jpeg'],
      if (codecPreference != null && codecPreference.isNotEmpty)
        'codec_preference': codecPreference,
      'chroma': chroma,
      'quality_mode': qualityMode,
      if (maxWidth != null) 'max_width': maxWidth.clamp(160, 7680),
      if (maxHeight != null) 'max_height': maxHeight.clamp(90, 4320),
    };
    final bool isInterFrame = (codecs ?? const <String>[]).any(
      (c) => c == 'h264' || c == 'hevc',
    );
    _frameDecryptIsolate?.setInterFrameMode(isInterFrame || dirtyRects);
    return sendEncrypted(
      BinaryOpcode.viewportResize,
      Uint8List.fromList(utf8.encode(jsonEncode(payload))),
    );
  }

  bool requestSnapshot({
    int maxWidth = 640,
    int maxHeight = 360,
    int quality = 55,
  }) {
    final Map<String, dynamic> payload = <String, dynamic>{
      'snapshot': true,
      'stream_enabled': false,
      'width': maxWidth.clamp(160, 7680),
      'height': maxHeight.clamp(90, 4320),
      'quality': quality.clamp(10, 100),
      'frame_ack': true,
    };
    return sendEncrypted(
      BinaryOpcode.viewportResize,
      Uint8List.fromList(utf8.encode(jsonEncode(payload))),
    );
  }

  bool sendClipboard(String text) =>
      sendEncrypted(BinaryOpcode.clip, Uint8List.fromList(utf8.encode(text)));

  bool requestClipboard() => sendEncrypted(BinaryOpcode.clip, Uint8List(0));

  bool sendAudioCommand(String action, {int steps = 1}) {
    return sendEncrypted(
      BinaryOpcode.audio,
      Uint8List.fromList(
        utf8.encode(jsonEncode({'action': action, 'steps': steps})),
      ),
    );
  }

  bool requestKeyframe() =>
      sendEncrypted(BinaryOpcode.frameSync, Uint8List.fromList(utf8.encode('{}')));

  bool setStreamEnabled(bool enabled) => sendEncrypted(
        BinaryOpcode.viewportResize,
        Uint8List.fromList(utf8.encode(jsonEncode({'stream_enabled': enabled}))),
      );

  bool sendPanicKill() => sendEncrypted(
        BinaryOpcode.hitl,
        Uint8List.fromList(utf8.encode(jsonEncode({'action': 'PANIC_KILL_ALL'}))),
      );

  bool requestDisplayEnum({int? switchMonitorIndex}) {
    final Uint8List payload = switchMonitorIndex == null
        ? Uint8List(0)
        : Uint8List.fromList(
            utf8.encode(jsonEncode({'monitor': switchMonitorIndex})),
          );
    return sendEncrypted(BinaryOpcode.displayEnum, payload);
  }

  bool sendOllamaPrompt(String prompt,
      {String model = 'qwen2.5-coder:latest'}) {
    return sendEncrypted(
      BinaryOpcode.llmStream,
      Uint8List.fromList(
        utf8.encode(jsonEncode({'model': model, 'prompt': prompt})),
      ),
    );
  }

  Future<Map<String, dynamic>> sendAiControlRequest(
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    await ensureConnected(timeout: const Duration(seconds: 7));
    final String reqId =
        'ai-${DateTime.now().microsecondsSinceEpoch}-${_rnd.nextInt(9999)}';
    final Completer<Map<String, dynamic>> completer =
        Completer<Map<String, dynamic>>();
    final sub = aiControlStream.listen(
      (msg) {
        if (!completer.isCompleted && (msg['req_id'] ?? '') == reqId) {
          completer.complete(msg);
        }
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.complete(<String, dynamic>{
            'ok': false,
            'error': 'Connection closed while awaiting OP_AI_CONTROL response.',
          });
        }
      },
    );
    final stateSub = stateStream.listen((snap) {
      if (!snap.isConnected && !snap.isConnecting && !completer.isCompleted) {
        completer.complete(<String, dynamic>{
          'ok': false,
          'error': snap.errorMessage ??
              'Connection lost while awaiting OP_AI_CONTROL response from $hostIp:$port.',
        });
      }
    });
    try {
      final body = <String, dynamic>{...payload, 'req_id': reqId};
      final sent = sendEncrypted(
        BinaryOpcode.aiControl,
        Uint8List.fromList(utf8.encode(jsonEncode(body))),
      );
      if (!sent) {
        return <String, dynamic>{
          'ok': false,
          'error': 'Unable to transmit OP_AI_CONTROL frame.',
        };
      }
      return await completer.future.timeout(
        timeout,
        onTimeout: () => <String, dynamic>{
          'ok': false,
          'error': 'Timed out awaiting OP_AI_CONTROL response from $hostIp:$port.',
        },
      );
    } finally {
      await sub.cancel();
      await stateSub.cancel();
    }
  }

  Future<Map<String, dynamic>> discoverApps({
    String? category,
    bool forceRefresh = false,
  }) =>
      sendAiControlRequest(<String, dynamic>{
        'action': 'discover_apps',
        if (category != null && category.isNotEmpty) 'category': category,
        'force_refresh': forceRefresh,
      });

  Future<Map<String, dynamic>> launchApp({
    String? category,
    String? appId,
    String? appName,
    String? url,
    bool remember = false,
  }) =>
      sendAiControlRequest(<String, dynamic>{
        'action': 'launch_app',
        if (category != null && category.isNotEmpty) 'category': category,
        if (appId != null && appId.isNotEmpty) 'app_id': appId,
        if (appName != null && appName.isNotEmpty) 'app_name': appName,
        if (url != null && url.isNotEmpty) 'url': url,
        'remember': remember,
      });

  Future<Map<String, dynamic>> getHostMemory({bool includeApps = true}) =>
      sendAiControlRequest(<String, dynamic>{
        'action': 'memory_get',
        'include_apps': includeApps,
      });

  Future<Map<String, dynamic>> updateHostMemory(Map<String, dynamic> patch) =>
      sendAiControlRequest(<String, dynamic>{
        'action': 'memory_update',
        ...patch,
      });

  Future<Map<String, dynamic>> captureVisionSnapshot({
    int maxWidth = 1280,
    int maxHeight = 720,
    int quality = 70,
  }) =>
      sendAiControlRequest(
        <String, dynamic>{
          'action': 'capture_snapshot',
          'max_width': maxWidth,
          'max_height': maxHeight,
          'quality': quality,
        },
        timeout: const Duration(seconds: 12),
      );

  Future<Map<String, dynamic>> getHealthSnapshot() =>
      sendAiControlRequest(<String, dynamic>{'action': 'health_snapshot'});

  Future<Map<String, dynamic>> readHostClipboard() =>
      sendAiControlRequest(<String, dynamic>{'action': 'clipboard_read'});

  Future<Map<String, dynamic>> writeHostClipboard(String text) =>
      sendAiControlRequest(<String, dynamic>{
        'action': 'clipboard_write',
        'text': text,
      });

  Future<Map<String, dynamic>> fetchReleaseManifestViaRelay({
    String? tag,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    await ensureConnected(timeout: const Duration(seconds: 7));
    final String reqId =
        'upd-${DateTime.now().microsecondsSinceEpoch}-${_rnd.nextInt(9999)}';
    final Completer<Map<String, dynamic>> completer =
        Completer<Map<String, dynamic>>();
    final sub = updateTriggerStream.listen(
      (msg) {
        if (!completer.isCompleted && (msg['req_id'] ?? '') == reqId) {
          completer.complete(msg);
        }
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.complete(<String, dynamic>{
            'event': 'UPDATE_ERROR',
            'error': 'Connection closed while awaiting OP_UPDATE_TRIGGER response.',
          });
        }
      },
    );
    final stateSub = stateStream.listen((snap) {
      if (!snap.isConnected && !snap.isConnecting && !completer.isCompleted) {
        completer.complete(<String, dynamic>{
          'event': 'UPDATE_ERROR',
          'error': snap.errorMessage ??
              'Connection lost while awaiting manifest relay from $hostIp:$port.',
        });
      }
    });
    try {
      final body = <String, dynamic>{
        'action': 'relay_manifest',
        'req_id': reqId,
        if (tag != null && tag.isNotEmpty) 'tag': tag,
      };
      final sent = sendEncrypted(
        BinaryOpcode.updateTrigger,
        Uint8List.fromList(utf8.encode(jsonEncode(body))),
      );
      if (!sent) {
        return <String, dynamic>{
          'event': 'UPDATE_ERROR',
          'error': 'Unable to transmit OP_UPDATE_TRIGGER frame.',
        };
      }
      return await completer.future.timeout(
        timeout,
        onTimeout: () => <String, dynamic>{
          'event': 'UPDATE_ERROR',
          'error': 'Timed out awaiting manifest relay from $hostIp:$port.',
        },
      );
    } finally {
      await sub.cancel();
      await stateSub.cancel();
    }
  }

  @visibleForTesting
  void updateHostProtocolMetadataForTest(Map<String, dynamic> decoded) =>
      _updateHostProtocolMetadata(decoded);

  void _updateHostProtocolMetadata(Map<String, dynamic> decoded) {
    bool changed = false;
    if (decoded['stream_caps'] is Map) {
      _hostStreamCaps = Map<String, dynamic>.from(
        decoded['stream_caps'] as Map,
      );
    }

    final rawAppVer =
        (decoded['app_version'] ?? decoded['version'])?.toString().trim();
    if (rawAppVer != null && rawAppVer.isNotEmpty && rawAppVer != _hostAppVersion) {
      _hostAppVersion = rawAppVer;
      changed = true;
    }

    int? parsedProto;
    final rawProtoNum = decoded['protocol_version'];
    if (rawProtoNum is num && rawProtoNum.isFinite) {
      parsedProto = rawProtoNum.toInt();
    } else if (decoded['protocol'] is String) {
      final match = RegExp(r'(\d+)').firstMatch(decoded['protocol'] as String);
      if (match != null) {
        parsedProto = int.tryParse(match.group(1) ?? '');
      }
    }
    if (parsedProto != null && parsedProto != _hostProtocolVersion) {
      _hostProtocolVersion = parsedProto;
      changed = true;
    }

    final rawMinProto = decoded['min_protocol_version'];
    if (rawMinProto is num && rawMinProto.isFinite) {
      final nextMin = rawMinProto.toInt();
      if (nextMin != _hostMinProtocolVersion) {
        _hostMinProtocolVersion = nextMin;
        changed = true;
      }
    }

    final rawMinClient = decoded['min_compatible_client']?.toString().trim();
    if (rawMinClient != null && rawMinClient.isNotEmpty) {
      if (rawMinClient != _hostMinCompatibleClient) {
        _hostMinCompatibleClient = rawMinClient;
        changed = true;
      }
    }

    if (decoded['capabilities'] is List) {
      final caps = (decoded['capabilities'] as List)
          .map((e) => e.toString().trim())
          .where((e) => e.isNotEmpty)
          .toList(growable: false);
      if (!listEquals(caps, _hostCapabilities)) {
        _hostCapabilities = caps;
        changed = true;
      }
    }

    final skew = evaluateHostVersionSkew(
      clientAppVersion: clientAppVersion,
      minSupportedHostProtocolVersion: kMinSupportedHostProtocolVersion,
      hostAppVersion: _hostAppVersion,
      hostProtocolVersion: _hostProtocolVersion,
      hostMinProtocolVersion: _hostMinProtocolVersion,
      hostMinCompatibleClient: _hostMinCompatibleClient,
    );
    if (skew.warning != _versionSkewWarning ||
        skew.incompatible != _isProtocolIncompatible) {
      _versionSkewWarning = skew.warning;
      _isProtocolIncompatible = skew.incompatible;
      changed = true;
    }

    if (changed) {
      _emitState();
    }
  }

  Future<List<Map<String, dynamic>>> listHostRelayModels({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    await ensureConnected(timeout: const Duration(seconds: 6));
    final String reqId =
        'llmlist-${DateTime.now().microsecondsSinceEpoch}-${_rnd.nextInt(9999)}';
    final Completer<List<Map<String, dynamic>>> completer =
        Completer<List<Map<String, dynamic>>>();
    final sub = llmTokenStream.listen(
      (chunk) {
        if (completer.isCompleted || !chunk.startsWith('{')) return;
        try {
          final decoded = jsonDecode(chunk);
          if (decoded is Map<String, dynamic> && decoded['req_id'] == reqId) {
            if (decoded['models'] is List) {
              completer.complete(
                (decoded['models'] as List)
                    .whereType<Map>()
                    .map((m) => Map<String, dynamic>.from(m))
                    .toList(growable: false),
              );
            } else {
              completer.complete(const <Map<String, dynamic>>[]);
            }
          }
        } catch (_) {}
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.complete(const <Map<String, dynamic>>[]);
        }
      },
    );
    final stateSub = stateStream.listen((snap) {
      if (!snap.isConnected && !snap.isConnecting && !completer.isCompleted) {
        completer.complete(const <Map<String, dynamic>>[]);
      }
    });
    try {
      final sent = sendEncrypted(
        BinaryOpcode.llmStream,
        Uint8List.fromList(
          utf8.encode(jsonEncode({'action': 'list_models', 'req_id': reqId})),
        ),
      );
      if (!sent) return const <Map<String, dynamic>>[];
      return await completer.future.timeout(
        timeout,
        onTimeout: () => const <Map<String, dynamic>>[],
      );
    } finally {
      await sub.cancel();
      await stateSub.cancel();
    }
  }

  static const int _maxRelayResponseChars = 512 * 1024;

  Future<String> chatOverHostRelay({
    required String model,
    required List<Map<String, dynamic>> messages,
    String backend = 'ollama',
    Duration timeout = const Duration(seconds: 55),
  }) async {
    await ensureConnected(timeout: const Duration(seconds: 7));
    final String reqId =
        'llmchat-${DateTime.now().microsecondsSinceEpoch}-${_rnd.nextInt(9999)}';
    final StringBuffer buffer = StringBuffer();
    final Completer<String> completer = Completer<String>();
    final sub = llmTokenStream.listen(
      (chunk) {
        if (completer.isCompleted) return;
        final trimmed = chunk.trimLeft();
        if (!trimmed.startsWith('{')) return;
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is! Map<String, dynamic>) return;
          final cid = decoded['req_id']?.toString() ?? '';
          if (cid != reqId) return;
          if (decoded['error'] != null) {
            completer.completeError(StateError(decoded['error'].toString()));
            return;
          }
          if (decoded['token'] is String) {
            final String tok = decoded['token'] as String;
            if (buffer.length + tok.length <= _maxRelayResponseChars) {
              buffer.write(tok);
            }
          }
          if (decoded['done'] == true) {
            completer.complete(buffer.toString());
          }
        } catch (_) {}
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.completeError(
            StateError('Connection closed during Host AI Relay chat.'),
          );
        }
      },
    );
    final stateSub = stateStream.listen((snap) {
      if (!snap.isConnected && !snap.isConnecting && !completer.isCompleted) {
        completer.completeError(
          StateError(
            snap.errorMessage ??
                'Connection lost during Host AI Relay chat ($hostIp:$port).',
          ),
        );
      }
    });
    try {
      final sent = sendEncrypted(
        BinaryOpcode.llmStream,
        Uint8List.fromList(
          utf8.encode(jsonEncode({
            'action': 'chat',
            'req_id': reqId,
            'model': model,
            'backend': backend,
            'messages': messages,
          })),
        ),
      );
      if (!sent) {
        throw StateError('Failed to send encrypted OP_LLM_STREAM relay chat');
      }
      return await completer.future.timeout(timeout);
    } finally {
      await sub.cancel();
      await stateSub.cancel();
    }
  }

  Future<bool> respondToHitlChallenge(Map<String, dynamic> challenge) async {
    final String approvalId = (challenge['approval_id'] ?? '').toString();
    final String nonce =
        (challenge['challenge_nonce'] ?? challenge['nonce'] ?? '').toString();
    final String command =
        (challenge['command'] ?? challenge['proposed_command'] ?? '').toString();
    if (approvalId.isEmpty || _inFlightHitlIds.contains(approvalId)) return false;
    _inFlightHitlIds.add(approvalId);
    try {
      final gateRes = await BiometricSecurityGate.instance.verifyApproval(
        commandId: approvalId,
        shellCommand: command,
        targetHostId: hostIp,
        riskLevel: 'CRITICAL',
      );

      if (!gateRes.isApproved) {
        return sendEncrypted(
          BinaryOpcode.hitl,
          Uint8List.fromList(utf8.encode(jsonEncode({
            'approval_id': approvalId,
            'approved': false,
          }))),
        );
      }

      final Uint8List secretBytes = utf8.encode(sharedSecret.trim());
      final String sig;
      try {
        final hmac = crypto_pkg.Hmac(crypto_pkg.sha256, secretBytes);
        sig = hmac.convert(utf8.encode('$approvalId:$nonce:$command')).toString();
      } finally {
        zeroize(secretBytes);
      }

      return sendEncrypted(
        BinaryOpcode.hitl,
        Uint8List.fromList(utf8.encode(jsonEncode({
          'approval_id': approvalId,
          'approved': true,
          'signature': sig,
        }))),
      );
    } finally {
      _inFlightHitlIds.remove(approvalId);
    }
  }

  Future<ShellResult> executeCommand(
    String command, {
    Duration timeout = const Duration(seconds: 45),
  }) {
    final Future<ShellResult> next = _shellQueue.then((_) async {
      await ensureConnected(timeout: const Duration(seconds: 7));

      final Completer<ShellResult> completer = Completer<ShellResult>();
      String? expectedCommandId;
      final Set<String> activeHitlApprovalIds = <String>{};
      late final StreamSubscription<ShellResult> shellSub;
      late final StreamSubscription<Map<String, dynamic>> hitlSub;
      late final StreamSubscription<HostConnectionSnapshot> stateSub;

      shellSub = shellResultStream.listen(
        (res) {
          if (completer.isCompleted) return;
          final String? resId = res.commandId?.trim();
          if (resId != null && resId.isNotEmpty) {
            if (expectedCommandId != null &&
                resId != expectedCommandId &&
                !activeHitlApprovalIds.contains(resId)) {
              return;
            }
          } else if (res.command.isNotEmpty && res.command != command) {
            return;
          }
          completer.complete(res);
        },
        onDone: () {
          if (!completer.isCompleted) {
            completer.complete(ShellResult(
              status: 'error',
              exitCode: -1,
              output:
                  'Connection closed while awaiting response from $hostIp:$port.',
              command: command,
            ));
          }
        },
      );
      hitlSub = hitlChallengeStream.listen((chal) {
        final approvalId = (chal['approval_id'] ?? '').toString().trim();
        if (approvalId.isNotEmpty) {
          activeHitlApprovalIds.add(approvalId);
        }
        unawaited(respondToHitlChallenge(chal).catchError((_) => false));
      });
      stateSub = stateStream.listen((snap) {
        if (!snap.isConnected && !snap.isConnecting && !completer.isCompleted) {
          completer.complete(ShellResult(
            status: 'error',
            exitCode: -1,
            output: snap.errorMessage ??
                'Connection lost while awaiting response from $hostIp:$port.',
            command: command,
          ));
        }
      });

      try {
        final int? txSeq = sendEncryptedWithSeq(
          BinaryOpcode.shell,
          Uint8List.fromList(utf8.encode(command)),
        );
        if (txSeq == null) {
          throw StateError('Unable to transmit encrypted shell command.');
        }
        expectedCommandId = 'cmd-$txSeq';
        return await completer.future.timeout(
          timeout,
          onTimeout: () => ShellResult(
            status: 'timeout',
            exitCode: -1,
            output: 'Command timed out awaiting response from $hostIp:$port.',
            command: command,
          ),
        );
      } finally {
        await shellSub.cancel();
        await hitlSub.cancel();
        await stateSub.cancel();
      }
    });
    _shellQueue = next.then((_) {}, onError: (_) {});
    return next;
  }

  bool _sendPingNow() {
    if (_disposed ||
        !_isVaultEstablished ||
        _crypto == null ||
        _channel == null) {
      return false;
    }
    final Uint8List pkt = _crypto!.encryptWirePacket(
      BinaryOpcode.ping,
      Uint8List(0),
    );
    final int seq = (pkt[4] << 24) | (pkt[5] << 16) | (pkt[6] << 8) | pkt[7];
    if (_pendingPings.length >= 4) {
      _pendingPings.remove(_pendingPings.keys.first)?.stop();
    }
    _pendingPings[seq] = Stopwatch()..start();
    try {
      _channel!.sink.add(pkt);
      return true;
    } catch (_) {
      _pendingPings.remove(seq)?.stop();
      return false;
    }
  }

  void _startTimers() {
    _pingTimer?.cancel();
    _watchdogTimer?.cancel();

    _pingTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (_disposed || !_isVaultEstablished) return;
      if (!_sendPingNow()) {
        _handleDisconnect('Heartbeat ping transmit failed.', null);
      }
    });

    _watchdogTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_disposed || !_isConnected) return;
      _pruneFrameThroughput(DateTime.now().millisecondsSinceEpoch);
      final silenceSec = DateTime.now().difference(_lastInboundAt).inSeconds;
      if (silenceSec >= 12) {
        _handleDisconnect(
          'Heartbeat watchdog timeout ($silenceSec s silence)',
          null,
        );
      }
    });
  }

  void _handleDisconnect(
    String reason,
    Completer<void>? connectCompleter, {
    Object? errorOverride,
  }) {
    final String lower = reason.toLowerCase();
    final bool permanentAuthOrPolicyFailure = _authRejected ||
        lower.contains('auth') ||
        lower.contains('blacklisted') ||
        lower.contains('geofence') ||
        lower.contains('pairing secret required') ||
        lower.contains('origin not permitted');
    if (permanentAuthOrPolicyFailure) {
      _authRejected = true;
    }
    _cleanupTransportOnly();
    _setError(reason);

    final bool willReconnect =
        !_disposed && !_manualDisconnect && !permanentAuthOrPolicyFailure;
    if (willReconnect) {
      _scheduleReconnect();
    } else {
      _phase = permanentAuthOrPolicyFailure
          ? HostConnectionPhase.authFailed
          : HostConnectionPhase.disconnected;
      _emitState();
    }

    if (connectCompleter != null) {
      if (_connectCompleter == connectCompleter) {
        _connectCompleter = null;
      }
      if (!connectCompleter.isCompleted) {
        connectCompleter.completeError(errorOverride ?? StateError(reason));
      }
    }
  }

  void _scheduleReconnect() {
    if (_disposed || _manualDisconnect || _authRejected) return;
    if (_reconnectTimer?.isActive ?? false) {
      _phase = HostConnectionPhase.reconnecting;
      _emitState();
      return;
    }
    final int attemptIndex = _reconnectAttempt;
    _reconnectAttempt++;
    final double jitter = 0.8 + (_rnd.nextDouble() * 0.4);
    final int delayMs = computeReconnectDelayMs(
      attemptIndex,
      jitterFactor: jitter,
    );
    _phase = HostConnectionPhase.reconnecting;
    _emitState();
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      _reconnectTimer = null;
      if (_disposed || _manualDisconnect || _authRejected) return;
      unawaited(ensureConnected().catchError((_) {}));
    });
  }

  void _cleanupTransportOnly() {
    _connectionGeneration++;
    _pingTimer?.cancel();
    _pingTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    for (final sw in _pendingPings.values) {
      sw.stop();
    }
    _pendingPings.clear();
    _isConnected = false;
    _isAuthenticated = false;
    _isVaultEstablished = false;
    _authChallengeResponded = false;
    _isConnecting = false;
    _mutualInFlight = false;
    _connectedSince = null;
    _latencyMs = null;
    _lastFrame = null;
    _lastVideoFrame = null;
    _lastFrameSeq = 0;
    _hostStreamCaps = const <String, dynamic>{};
    _hostAppVersion = null;
    _hostProtocolVersion = null;
    _hostMinProtocolVersion = null;
    _hostMinCompatibleClient = null;
    _hostCapabilities = const <String>[];
    _versionSkewWarning = null;
    _isProtocolIncompatible = false;
    _lastMonitors = const <Map<String, dynamic>>[];
    _resetFrameThroughput();
    _resetReassembler(recreate: !_disposed);
    _frameDecryptIsolate?.dispose();
    _frameDecryptIsolate = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    try {
      _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    _crypto?.dispose();
    _crypto = null;
  }

  void retain() {
    _retainCount++;
  }

  void release() {
    if (_retainCount <= 0) return;
    _retainCount--;
    if (_retainCount == 0) {
      disconnect();
    }
  }

  void disconnect() {
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;
    final pendingCompleter = _connectCompleter;
    _connectCompleter = null;
    _cleanupTransportOnly();
    _phase = HostConnectionPhase.disconnected;
    _emitState();
    if (pendingCompleter != null && !pendingCompleter.isCompleted) {
      pendingCompleter.completeError(StateError('Connection closed by client.'));
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _liveStreamCount = 0;
    _liveStreamOwners.clear();
    disconnect();
    _inFlightHitlIds.clear();
    _frameDecryptIsolate?.dispose();
    _frameDecryptIsolate = null;
    frameKbPerSecNotifier.dispose();
    activeLiveStreamOwnerNotifier.dispose();
    _resetReassembler(recreate: false);
    unawaited(_frameCtrl.close());
    unawaited(_videoFrameCtrl.close());
    unawaited(_telemetryCtrl.close());
    unawaited(_shellCtrl.close());
    unawaited(_fileAckCtrl.close());
    unawaited(_clipCtrl.close());
    unawaited(_llmCtrl.close());
    unawaited(_displayEnumCtrl.close());
    unawaited(_hitlRawCtrl.close());
    unawaited(_aiControlCtrl.close());
    unawaited(_updateTriggerCtrl.close());
    unawaited(_stateCtrl.close());
  }
}

/// Manages pooled, AEAD-authenticated persistent connections keyed by host endpoint.
class HostConnectionPool {
  static final HostConnectionPool instance = HostConnectionPool._();
  HostConnectionPool._();

  static const int _maxPoolEntries = 32;

  final Map<String, HostConnectionClient> _clients =
      <String, HostConnectionClient>{};

  static String _key(String ip, int port) => '${ip.trim()}:$port';

  void _evictIdleIfNeeded() {
    if (_clients.length < _maxPoolEntries) return;
    final idleKeys = <String>[];
    _clients.forEach((key, client) {
      if (client._disposed ||
          (client._retainCount <= 0 &&
              !client._isConnected &&
              !client._isConnecting)) {
        idleKeys.add(key);
      }
    });
    for (final k in idleKeys) {
      _clients.remove(k)?.dispose();
      if (_clients.length < _maxPoolEntries) break;
    }
  }

  HostConnectionClient acquire({
    required String hostIp,
    int port = 8765,
    required String sharedSecret,
    bool useTls = false,
    String? certFingerprint,
  }) {
    final String cleanIp = hostIp.trim();
    final String k = _key(cleanIp, port);
    final String normFp = normalizeCertFingerprint(certFingerprint ?? '');
    final HostConnectionClient? existing = _clients[k];
    if (existing != null &&
        !existing._disposed &&
        existing.sharedSecret.trim() == sharedSecret.trim() &&
        existing.useTls == useTls &&
        normalizeCertFingerprint(existing.certFingerprint ?? '') == normFp) {
      return existing;
    }
    existing?.dispose();
    _clients.remove(k);
    _evictIdleIfNeeded();
    final created = HostConnectionClient(
      hostIp: cleanIp,
      port: port,
      sharedSecret: sharedSecret,
      useTls: useTls,
      certFingerprint: certFingerprint,
    );
    _clients[k] = created;
    return created;
  }

  void invalidate(String hostIp, {int? port}) {
    final String cleanIp = hostIp.trim();
    if (port != null) {
      final k = _key(cleanIp, port);
      _clients.remove(k)?.dispose();
      return;
    }
    final prefix = '$cleanIp:';
    final keysToRemove =
        _clients.keys.where((k) => k.startsWith(prefix)).toList(growable: false);
    for (final k in keysToRemove) {
      _clients.remove(k)?.dispose();
    }
  }

  void disposeAll() {
    for (final client in _clients.values) {
      client.dispose();
    }
    _clients.clear();
  }
}
