import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'constants.dart';

/// Client-to-host `OP_HELLO` (`0x10`) capability negotiation payload.
@immutable
class HelloRequest {
  final String appVersion;
  final int protocolVersion;
  final int minProtocolVersion;
  final List<String> capabilities;

  const HelloRequest({
    required this.appVersion,
    this.protocolVersion = kProtocolVersion,
    this.minProtocolVersion = kMinProtocolVersion,
    this.capabilities = const <String>[],
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'app_version': appVersion,
        'protocol_version': protocolVersion,
        'min_protocol_version': minProtocolVersion,
        'capabilities': capabilities,
      };

  Uint8List encodeBytes() => Uint8List.fromList(utf8.encode(jsonEncode(toJson())));

  factory HelloRequest.fromJson(Map<String, dynamic> json) {
    final int pv = (json['protocol_version'] is num)
        ? (json['protocol_version'] as num).toInt()
        : kMinProtocolVersion;
    final int minPv = (json['min_protocol_version'] is num)
        ? (json['min_protocol_version'] as num).toInt()
        : kMinProtocolVersion;
    final List<String> caps = json['capabilities'] is List
        ? (json['capabilities'] as List)
            .map((Object? e) => e?.toString().trim() ?? '')
            .where((String e) => e.isNotEmpty)
            .toList(growable: false)
        : const <String>[];
    return HelloRequest(
      appVersion: (json['app_version'] ?? json['version'] ?? '').toString().trim(),
      protocolVersion: pv,
      minProtocolVersion: minPv,
      capabilities: caps,
    );
  }
}

/// Host-to-client `OP_HELLO` (`0x10`) response payload.
@immutable
class HelloResponse {
  final String event;
  final String appVersion;
  final String version;
  final int protocolVersion;
  final int minProtocolVersion;
  final String minCompatibleClient;
  final List<String> capabilities;
  final bool compatible;
  final bool upgradeRequired;
  final String hostname;
  final String os;

  const HelloResponse({
    this.event = 'HELLO',
    required this.appVersion,
    required this.version,
    required this.protocolVersion,
    required this.minProtocolVersion,
    required this.minCompatibleClient,
    required this.capabilities,
    required this.compatible,
    required this.upgradeRequired,
    this.hostname = '',
    this.os = '',
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'event': event,
        'app_version': appVersion,
        'version': version,
        'protocol_version': protocolVersion,
        'min_protocol_version': minProtocolVersion,
        'min_compatible_client': minCompatibleClient,
        'capabilities': capabilities,
        'compatible': compatible,
        'upgrade_required': upgradeRequired,
        if (hostname.isNotEmpty) 'hostname': hostname,
        if (os.isNotEmpty) 'os': os,
      };

  Uint8List encodeBytes() => Uint8List.fromList(utf8.encode(jsonEncode(toJson())));

  factory HelloResponse.fromJson(Map<String, dynamic> json) {
    final String appVer =
        (json['app_version'] ?? json['version'] ?? '').toString().trim();
    final List<String> caps = json['capabilities'] is List
        ? (json['capabilities'] as List)
            .map((Object? e) => e?.toString().trim() ?? '')
            .where((String e) => e.isNotEmpty)
            .toList(growable: false)
        : const <String>[];
    return HelloResponse(
      event: (json['event'] ?? 'HELLO').toString(),
      appVersion: appVer,
      version: (json['version'] ?? appVer).toString().trim(),
      protocolVersion: (json['protocol_version'] is num)
          ? (json['protocol_version'] as num).toInt()
          : kMinProtocolVersion,
      minProtocolVersion: (json['min_protocol_version'] is num)
          ? (json['min_protocol_version'] as num).toInt()
          : kMinProtocolVersion,
      minCompatibleClient:
          (json['min_compatible_client'] ?? '0.120.0').toString().trim(),
      capabilities: caps,
      compatible: json['compatible'] != false,
      upgradeRequired: json['upgrade_required'] == true,
      hostname: (json['hostname'] ?? '').toString(),
      os: (json['os'] ?? '').toString(),
    );
  }
}

/// Wire Protocol `OP_HELLO` (`0x10`) negotiation helpers.
abstract final class HelloNegotiation {
  static const List<String> defaultHostCapabilities = <String>[
    'frame_ack',
    'frame_ack_v2',
    'frame_envelope',
    'dirty_rects',
    'snapshot',
    'cursor_overlay',
    'udp_discovery',
    'x25519_aead',
    'op_hello',
    'op_update_trigger',
    'manifest_relay',
    'self_update_ab',
  ];

  /// Negotiates a [HelloResponse] for a connecting client [request].
  static HelloResponse negotiate({
    required HelloRequest request,
    required String hostAppVersion,
    int hostProtocolVersion = kProtocolVersion,
    int hostMinProtocolVersion = kMinProtocolVersion,
    String minCompatibleClient = '0.120.0',
    List<String> hostCapabilities = defaultHostCapabilities,
    String hostname = '',
    String os = '',
  }) {
    final bool protoOk = request.protocolVersion >= hostMinProtocolVersion &&
        request.minProtocolVersion <= hostProtocolVersion;
    final Set<String> clientCaps = request.capabilities.toSet();
    final List<String> negotiatedCaps = clientCaps.isEmpty
        ? List<String>.unmodifiable(hostCapabilities)
        : List<String>.unmodifiable(
            hostCapabilities.where(
              (String c) => clientCaps.contains(c) || c == 'op_hello',
            ),
          );

    return HelloResponse(
      appVersion: hostAppVersion,
      version: hostAppVersion,
      protocolVersion: hostProtocolVersion,
      minProtocolVersion: hostMinProtocolVersion,
      minCompatibleClient: minCompatibleClient,
      capabilities: negotiatedCaps.isEmpty
          ? List<String>.unmodifiable(hostCapabilities)
          : negotiatedCaps,
      compatible: protoOk,
      upgradeRequired: !protoOk,
      hostname: hostname,
      os: os,
    );
  }
}
