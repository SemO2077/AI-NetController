import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'constants.dart';

/// Parsed 12-byte canonical protocol header (`!2sBBII`).
typedef ProtocolHeader = ({
  int opcode,
  int flags,
  int seq,
  int payloadLength,
});

/// A parsed packet from the canonical binary wire stream.
@immutable
class ProtocolPacket {
  final int opcode;
  final int flags;
  final int seq;
  final Uint8List payload;

  const ProtocolPacket({
    required this.opcode,
    required this.flags,
    required this.seq,
    required this.payload,
  });

  bool get isEncrypted => (flags & ProtocolFlags.encrypted) != 0;
  bool get isCompressed => (flags & ProtocolFlags.compressed) != 0;
  bool get isFragmented => (flags & ProtocolFlags.isFragmented) != 0;
  bool get isLastFragment => (flags & ProtocolFlags.isLastFragment) != 0;
  bool get hasFrameMeta => (flags & ProtocolFlags.frameMeta) != 0;

  String get payloadAsString => utf8.decode(payload, allowMalformed: true);
}

/// Parses only the 12-byte canonical header starting at [offset].
///
/// Returns `null` if fewer than [kHeaderSize] bytes remain, the magic signature
/// does not match `0xC5 0x71`, or `payloadLength` exceeds [kMaxPayloadSize].
ProtocolHeader? parseHeader(Uint8List rawBytes, {int offset = 0}) {
  if (offset < 0 || rawBytes.length - offset < kHeaderSize) {
    return null;
  }
  if (rawBytes[offset] != kMagicByte0 || rawBytes[offset + 1] != kMagicByte1) {
    return null;
  }

  final int payloadLength = (rawBytes[offset + 8] << 24) |
      (rawBytes[offset + 9] << 16) |
      (rawBytes[offset + 10] << 8) |
      rawBytes[offset + 11];
  if (payloadLength < 0 || payloadLength > kMaxPayloadSize) {
    return null;
  }

  final int seq = (rawBytes[offset + 4] << 24) |
      (rawBytes[offset + 5] << 16) |
      (rawBytes[offset + 6] << 8) |
      rawBytes[offset + 7];

  return (
    opcode: rawBytes[offset + 2],
    flags: rawBytes[offset + 3],
    seq: seq,
    payloadLength: payloadLength,
  );
}

/// Writes the 12-byte big-endian canonical header into [buffer] starting at [offset].
void writeHeader(
  Uint8List buffer, {
  required int opcode,
  required int payloadLength,
  int flags = 0,
  int seq = 0,
  int offset = 0,
}) {
  if (offset < 0 || buffer.length - offset < kHeaderSize) {
    throw RangeError.range(offset, 0, buffer.length - kHeaderSize, 'offset');
  }
  if (payloadLength < 0 || payloadLength > kMaxPayloadSize) {
    throw RangeError.range(payloadLength, 0, kMaxPayloadSize, 'payloadLength');
  }
  buffer[offset] = kMagicByte0;
  buffer[offset + 1] = kMagicByte1;
  buffer[offset + 2] = opcode & 0xFF;
  buffer[offset + 3] = flags & 0xFF;
  buffer[offset + 4] = (seq >>> 24) & 0xFF;
  buffer[offset + 5] = (seq >>> 16) & 0xFF;
  buffer[offset + 6] = (seq >>> 8) & 0xFF;
  buffer[offset + 7] = seq & 0xFF;
  buffer[offset + 8] = (payloadLength >>> 24) & 0xFF;
  buffer[offset + 9] = (payloadLength >>> 16) & 0xFF;
  buffer[offset + 10] = (payloadLength >>> 8) & 0xFF;
  buffer[offset + 11] = payloadLength & 0xFF;
}

/// Packs an opcode and payload into the standard 12-byte framed binary packet.
Uint8List packPacket(
  int opcode,
  List<int> payload, {
  int flags = 0,
  int seq = 0,
}) {
  final int payloadLength = payload.length;
  final Uint8List buffer = Uint8List(kHeaderSize + payloadLength);
  writeHeader(
    buffer,
    opcode: opcode,
    payloadLength: payloadLength,
    flags: flags,
    seq: seq,
  );
  if (payloadLength > 0) {
    buffer.setRange(kHeaderSize, kHeaderSize + payloadLength, payload);
  }
  return buffer;
}

/// Parses raw incoming binary bytes into a [ProtocolPacket].
ProtocolPacket? parsePacket(Uint8List rawBytes) {
  final ProtocolHeader? header = parseHeader(rawBytes);
  if (header == null || rawBytes.length != kHeaderSize + header.payloadLength) {
    return null;
  }
  final Uint8List payload = Uint8List.sublistView(
    rawBytes,
    kHeaderSize,
    kHeaderSize + header.payloadLength,
  );
  return ProtocolPacket(
    opcode: header.opcode,
    flags: header.flags,
    seq: header.seq,
    payload: payload,
  );
}

/// Telemetry metrics decoded from `OP_TELEMETRY` (`0x02`).
@immutable
class TelemetryData {
  final String hostname;
  final double cpuPercent;
  final double ramPercent;
  final double? ramUsedGb;
  final double? ramTotalGb;
  final String os;
  final String status;
  final bool viewOnlyMode;
  final String? appVersion;
  final int? protocolVersion;
  final DateTime timestamp;

  TelemetryData({
    required this.hostname,
    required this.cpuPercent,
    required this.ramPercent,
    this.ramUsedGb,
    this.ramTotalGb,
    required this.os,
    required this.status,
    this.viewOnlyMode = false,
    this.appVersion,
    this.protocolVersion,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  factory TelemetryData.fromJson(Map<String, dynamic> json) {
    double? finiteDouble(dynamic raw) =>
        (raw is num && raw.isFinite) ? raw.toDouble() : null;
    final dynamic hostRaw = json['hostname'];
    final dynamic osRaw = json['os'];
    final dynamic statusRaw = json['status'];
    final dynamic appVerRaw = json['app_version'] ?? json['version'];
    final dynamic protoVerRaw = json['protocol_version'];
    return TelemetryData(
      hostname: hostRaw is String ? hostRaw : 'Host PC',
      cpuPercent: finiteDouble(json['cpu_percent']) ?? 0.0,
      ramPercent: finiteDouble(json['ram_percent']) ?? 0.0,
      ramUsedGb: finiteDouble(json['ram_used_gb']),
      ramTotalGb: finiteDouble(json['ram_total_gb']),
      os: osRaw is String ? osRaw : 'Windows',
      status: statusRaw is String ? statusRaw : 'ready',
      viewOnlyMode: json['view_only_mode'] == true,
      appVersion: appVerRaw is String ? appVerRaw : null,
      protocolVersion:
          (protoVerRaw is num && protoVerRaw.isFinite) ? protoVerRaw.toInt() : null,
    );
  }
}

/// HITL approval event decoded from `OP_HITL` (`0x05`).
@immutable
class HitlApprovalEvent {
  final String approvalId;
  final String command;
  final String reason;
  final double timestamp;

  bool get requiresBiometric => true;

  const HitlApprovalEvent({
    required this.approvalId,
    required this.command,
    required this.reason,
    required this.timestamp,
  });

  factory HitlApprovalEvent.fromJson(Map<String, dynamic> json) {
    final dynamic idRaw = json['approval_id'];
    final dynamic cmdRaw = json['command'];
    final dynamic reasonRaw = json['reason'];
    final dynamic tsRaw = json['timestamp'];
    return HitlApprovalEvent(
      approvalId: idRaw is String ? idRaw : '',
      command: cmdRaw is String ? cmdRaw : '',
      reason: reasonRaw is String ? reasonRaw : 'Requires operator approval',
      timestamp: (tsRaw is num && tsRaw.isFinite) ? tsRaw.toDouble() : 0.0,
    );
  }
}

/// Shell execution result decoded from `OP_SHELL` (`0x04`).
@immutable
class ShellResult {
  final String? commandId;
  final String status;
  final int exitCode;
  final String output;
  final String command;

  bool get isSuccess => status == 'success' && exitCode == 0;

  const ShellResult({
    this.commandId,
    required this.status,
    required this.exitCode,
    required this.output,
    required this.command,
  });

  factory ShellResult.fromJson(Map<String, dynamic> json) {
    final dynamic idRaw = json['command_id'];
    final dynamic statusRaw = json['status'];
    final dynamic exitRaw = json['exit_code'];
    final dynamic outRaw = json['output'];
    final dynamic cmdRaw = json['command'];
    return ShellResult(
      commandId: idRaw is String ? idRaw : null,
      status: statusRaw is String ? statusRaw : 'unknown',
      exitCode: (exitRaw is num && exitRaw.isFinite) ? exitRaw.toInt() : 0,
      output: outRaw is String ? outRaw : '',
      command: cmdRaw is String ? cmdRaw : '',
    );
  }
}
