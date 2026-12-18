/// LAN Discovery Services:
///  1. UDP 8766 `CST_DISCOVER_V1` responder (zero-secret JSON announcement).
///  2. Pure-Dart mDNS (RFC 6762 / 6763) responder for `_cst-agent._tcp.local.`
///     advertising PTR, SRV, TXT (`os`, `version`, `ai`, `hostname`, `tls`, `fp`),
///     and A records on `224.0.0.251:5353`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/protocol.dart'
    show kDefaultDiscoveryUdpPort, kDiscoveryProtocolToken;
import 'package:ainet_core/security.dart' show isAllowedAgentTargetIp;

class DiscoveryMetadata {
  const DiscoveryMetadata({
    required this.hostname,
    required this.osName,
    required this.version,
    required this.wsPort,
    required this.localIp,
    required this.tlsEnabled,
    this.tlsFingerprint = '',
    this.isPaused = false,
    this.subnetGeofenceOnly = true,
  });

  final String hostname;
  final String osName;
  final String version;
  final int wsPort;
  final String localIp;
  final bool tlsEnabled;
  final String tlsFingerprint;
  final bool isPaused;
  final bool subnetGeofenceOnly;
}

class DiscoveryService {
  DiscoveryService({
    required this.metadataProvider,
    required this.isIpBlacklisted,
    this.udpBindHost = '0.0.0.0',
    this.udpPort = kDefaultDiscoveryUdpPort,
    this.enableUdp = true,
    this.enableMdns = true,
  });

  final DiscoveryMetadata Function() metadataProvider;
  final bool Function(String ip) isIpBlacklisted;
  final String udpBindHost;
  final int udpPort;
  final bool enableUdp;
  final bool enableMdns;

  RawDatagramSocket? _udpSocket;
  StreamSubscription<RawSocketEvent>? _udpSub;
  int? _boundUdpPort;

  RawDatagramSocket? _mdnsSocket;
  StreamSubscription<RawSocketEvent>? _mdnsSub;
  Timer? _mdnsAnnounceTimer;
  bool _mdnsActive = false;

  final Map<String, List<int>> _replyHistoryMs = <String, List<int>>{};
  final Map<String, int> _mdnsLastReplyMs = <String, int>{};
  String? _cachedUdpKey;
  Uint8List? _cachedUdpPayload;
  String? _cachedMdnsKey;
  Uint8List? _cachedMdnsPayload;

  static final RegExp _mdnsSafeHostRe = RegExp(r'[^A-Za-z0-9-]');
  static final RegExp _mdnsTrimDashRe = RegExp(r'^-+|-+$');

  int? get boundUdpPort => _boundUdpPort;
  bool get mdnsActive => _mdnsActive;

  Future<void> start() async {
    if (enableUdp) {
      await _startUdp();
    }
    if (enableMdns) {
      await _startMdns();
    }
  }

  Future<void> _startUdp() async {
    try {
      final InternetAddress bindAddr =
          (udpBindHost == '127.0.0.1' || udpBindHost == 'localhost')
              ? InternetAddress.loopbackIPv4
              : InternetAddress.anyIPv4;
      final RawDatagramSocket sock = await RawDatagramSocket.bind(
        bindAddr,
        udpPort,
        reuseAddress: true,
      );
      sock.broadcastEnabled = true;
      _udpSocket = sock;
      _boundUdpPort = sock.port;

      _udpSub = sock.listen((RawSocketEvent ev) {
        if (ev != RawSocketEvent.read) return;
        Datagram? dg;
        while ((dg = sock.receive()) != null) {
          _handleUdpDatagram(sock, dg!);
        }
      });
    } catch (_) {
      _udpSocket = null;
      _boundUdpPort = null;
    }
  }

  void _handleUdpDatagram(RawDatagramSocket sock, Datagram dg) {
    final DiscoveryMetadata meta = metadataProvider();
    if (meta.isPaused) return;
    if (dg.data.isEmpty || dg.data.length > 64) return;
    final String text = ascii.decode(dg.data, allowInvalid: true).trim();
    if (text != kDiscoveryProtocolToken) return;

    final String senderIp = dg.address.address;
    if (isIpBlacklisted(senderIp)) return;
    if (meta.subnetGeofenceOnly && !isAllowedAgentTargetIp(senderIp)) return;

    // Rate limit 10 replies / sec per sender IP
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final List<int> recent = (_replyHistoryMs[senderIp] ?? <int>[])
        .where((int ts) => nowMs - ts < 1000)
        .toList();
    if (recent.length >= 10) return;
    recent.add(nowMs);
    _replyHistoryMs[senderIp] = recent;
    if (_replyHistoryMs.length > 256) {
      _replyHistoryMs.remove(_replyHistoryMs.keys.first);
    }

    final Uint8List respBytes = _getOrBuildUdpPayload(meta);
    try {
      sock.send(respBytes, dg.address, dg.port);
    } catch (_) {}
  }

  Uint8List _getOrBuildUdpPayload(DiscoveryMetadata meta) {
    final String key =
        '${meta.hostname}|${meta.wsPort}|${meta.tlsEnabled}|${meta.osName}|${meta.version}';
    if (_cachedUdpKey == key && _cachedUdpPayload != null) {
      return _cachedUdpPayload!;
    }
    final Uint8List built = buildUdpDiscoveryPayload(meta);
    _cachedUdpKey = key;
    _cachedUdpPayload = built;
    return built;
  }

  /// Zero-secret JSON payload matching `agent/agent.py`'s `_build_discovery_response`.
  static Uint8List buildUdpDiscoveryPayload(DiscoveryMetadata meta) {
    return Uint8List.fromList(utf8.encode(jsonEncode(<String, dynamic>{
      'protocol': kDiscoveryProtocolToken,
      'hostname': meta.hostname,
      'ws_port': meta.wsPort,
      'tls': meta.tlsEnabled,
      'os': meta.osName,
      'version': meta.version,
    })));
  }

  // ===========================================================================
  // Pure-Dart RFC 6762 / 6763 mDNS Responder (`_cst-agent._tcp.local.`)
  // ===========================================================================
  static final InternetAddress _mdnsMulticast = InternetAddress('224.0.0.251');
  static const int _mdnsPort = 5353;
  static const String kMdnsServiceType = '_cst-agent._tcp.local';

  Future<void> _startMdns() async {
    try {
      final RawDatagramSocket sock = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        _mdnsPort,
        reuseAddress: true,
        reusePort: !Platform.isWindows,
      );
      sock.multicastHops = 255;
      sock.multicastLoopback = true;
      sock.joinMulticast(_mdnsMulticast);
      _mdnsSocket = sock;
      _mdnsActive = true;

      _mdnsSub = sock.listen((RawSocketEvent ev) {
        if (ev != RawSocketEvent.read) return;
        Datagram? dg;
        while ((dg = sock.receive()) != null) {
          _handleMdnsPacket(sock, dg!);
        }
      });

      // Unsolicited announcement burst (RFC 6762 §8.3) + periodic refresh
      _sendMdnsAnnouncement(ttl: 120);
      _mdnsAnnounceTimer = Timer.periodic(
        const Duration(seconds: 60),
        (_) => _sendMdnsAnnouncement(ttl: 120),
      );
    } catch (_) {
      _mdnsActive = false;
      _mdnsSocket = null;
    }
  }

  void _handleMdnsPacket(RawDatagramSocket sock, Datagram dg) {
    if (dg.data.length < 12) return;
    final String senderIp = dg.address.address;
    if (isIpBlacklisted(senderIp)) return;

    final int flags = (dg.data[2] << 8) | dg.data[3];
    final bool isQuery = (flags & 0x8000) == 0;
    if (!isQuery) return;
    final int qdCount = (dg.data[4] << 8) | dg.data[5];
    if (qdCount == 0) return;

    // Check whether query mentions `_cst-agent._tcp.local` or `_services._dns-sd._udp.local`
    final String asciiScan =
        String.fromCharCodes(dg.data.where((int b) => b >= 0x20 && b <= 0x7E))
            .toLowerCase();
    if (asciiScan.contains('_cst-agent') || asciiScan.contains('_services')) {
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      final int? lastMs = _mdnsLastReplyMs[senderIp];
      if (lastMs != null && (nowMs - lastMs) < 200) return;
      if (_mdnsLastReplyMs.length >= 256) {
        _mdnsLastReplyMs.remove(_mdnsLastReplyMs.keys.first);
      }
      _mdnsLastReplyMs[senderIp] = nowMs;
      _sendMdnsAnnouncement(ttl: 120);
    }
  }

  void _sendMdnsAnnouncement({required int ttl}) {
    final RawDatagramSocket? sock = _mdnsSocket;
    if (sock == null) return;
    final DiscoveryMetadata meta = metadataProvider();
    if (meta.isPaused && ttl > 0) return;
    final Uint8List packet = _getOrBuildMdnsPayload(meta, ttl: ttl);
    try {
      sock.send(packet, _mdnsMulticast, _mdnsPort);
    } catch (_) {}
  }

  Uint8List _getOrBuildMdnsPayload(DiscoveryMetadata meta, {required int ttl}) {
    if (ttl != 120) {
      return buildMdnsResponsePacket(meta, ttl: ttl);
    }
    final String key =
        '${meta.hostname}|${meta.osName}|${meta.version}|${meta.wsPort}|${meta.localIp}|${meta.tlsEnabled}|${meta.tlsFingerprint}';
    if (_cachedMdnsKey == key && _cachedMdnsPayload != null) {
      return _cachedMdnsPayload!;
    }
    final Uint8List built = buildMdnsResponsePacket(meta, ttl: 120);
    _cachedMdnsKey = key;
    _cachedMdnsPayload = built;
    return built;
  }

  /// Builds an RFC 6762 DNS-SD mDNS response packet containing PTR, SRV, TXT, and A records.
  static Uint8List buildMdnsResponsePacket(
    DiscoveryMetadata meta, {
    int ttl = 120,
  }) {
    final String safeHost = meta.hostname
        .replaceAll(_mdnsSafeHostRe, '-')
        .replaceAll(_mdnsTrimDashRe, '');
    final String hostLabel = safeHost.isEmpty ? 'ainet-host' : safeHost;
    final String instanceName = '$hostLabel.$kMdnsServiceType';
    final String targetHost = '$hostLabel.local';

    final BytesBuilder b = BytesBuilder(copy: false);
    // DNS Header: ID=0, Flags=0x8400 (QR=1, AA=1), QD=0, AN=4, NS=0, AR=0
    b.add(<int>[0x00, 0x00, 0x84, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00]);

    // 1. PTR: _cst-agent._tcp.local -> <host>._cst-agent._tcp.local
    final Uint8List ptrRdata = _encodeDnsName(instanceName);
    _writeRecord(b, kMdnsServiceType, 12, 0x0001, ttl, ptrRdata);

    // 2. SRV: <host>._cst-agent._tcp.local -> priority=0, weight=0, port, target=<host>.local
    final BytesBuilder srvData = BytesBuilder(copy: false)
      ..add(<int>[0x00, 0x00, 0x00, 0x00, (meta.wsPort >> 8) & 0xFF, meta.wsPort & 0xFF])
      ..add(_encodeDnsName(targetHost));
    _writeRecord(b, instanceName, 33, 0x8001, ttl, srvData.toBytes());

    // 3. TXT: os, version, ai, hostname, tls, fp
    final List<String> txtPairs = <String>[
      'os=${meta.osName}',
      'version=${meta.version}',
      'ai=ollama-bridge',
      'hostname=${meta.hostname}',
      'tls=${meta.tlsEnabled ? "1" : "0"}',
      'fp=${meta.tlsEnabled ? meta.tlsFingerprint : ""}',
    ];
    final BytesBuilder txtData = BytesBuilder(copy: false);
    for (final String pair in txtPairs) {
      final List<int> bytes = utf8.encode(pair);
      if (bytes.length <= 255) {
        txtData.addByte(bytes.length);
        txtData.add(bytes);
      }
    }
    _writeRecord(b, instanceName, 16, 0x8001, ttl, txtData.toBytes());

    // 4. A: <host>.local -> IPv4
    final InternetAddress? ip = InternetAddress.tryParse(meta.localIp);
    final Uint8List ipBytes = (ip != null && ip.type == InternetAddressType.IPv4)
        ? ip.rawAddress
        : Uint8List.fromList(<int>[127, 0, 0, 1]);
    _writeRecord(b, targetHost, 1, 0x8001, ttl, ipBytes);

    return b.toBytes();
  }

  static void _writeRecord(
    BytesBuilder b,
    String name,
    int type,
    int rrClass,
    int ttl,
    Uint8List rdata,
  ) {
    b.add(_encodeDnsName(name));
    final ByteData meta = ByteData(10)
      ..setUint16(0, type, Endian.big)
      ..setUint16(2, rrClass, Endian.big)
      ..setUint32(4, ttl, Endian.big)
      ..setUint16(8, rdata.length, Endian.big);
    b.add(meta.buffer.asUint8List());
    b.add(rdata);
  }

  static Uint8List _encodeDnsName(String name) {
    final BytesBuilder b = BytesBuilder(copy: false);
    for (final String label in name.split('.')) {
      if (label.isEmpty) continue;
      final List<int> bytes = utf8.encode(label);
      b.addByte(bytes.length & 0x3F);
      b.add(bytes);
    }
    b.addByte(0);
    return b.toBytes();
  }

  /// Dynamically starts or stops the mDNS responder without restarting UDP discovery.
  Future<void> setMdnsEnabled(bool enabled) async {
    if (enabled) {
      if (!_mdnsActive) {
        await _startMdns();
      }
      return;
    }
    await _stopMdns();
  }

  Future<void> _stopMdns() async {
    _mdnsAnnounceTimer?.cancel();
    _mdnsAnnounceTimer = null;
    if (_mdnsActive) {
      _sendMdnsAnnouncement(ttl: 0); // mDNS goodbye packet
    }
    _mdnsActive = false;
    await _mdnsSub?.cancel();
    _mdnsSub = null;
    _mdnsSocket?.close();
    _mdnsSocket = null;
  }

  Future<void> stop() async {
    await _stopMdns();

    await _udpSub?.cancel();
    _udpSub = null;
    _udpSocket?.close();
    _udpSocket = null;
    _boundUdpPort = null;
  }
}
