import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../security/network_validators.dart';
import 'wol_packet.dart';

/// Outcome of a Wake-on-LAN broadcast dispatch.
@immutable
class WolDispatchResult {
  final bool success;
  final String mac;
  final List<String> targets;
  final int port;
  final int burstCount;
  final int latencyMs;
  final String? error;

  const WolDispatchResult({
    required this.success,
    required this.mac,
    required this.targets,
    required this.port,
    required this.burstCount,
    required this.latencyMs,
    this.error,
  });
}

/// Abstract UDP datagram sender for [WolBroadcaster] (testable without live sockets).
abstract interface class WolUdpTransport {
  Future<void> sendDatagram(
    Uint8List payload,
    InternetAddress target,
    int port,
  );
}

/// Real UDP broadcast transport using `RawDatagramSocket`.
class RawSocketWolTransport implements WolUdpTransport {
  const RawSocketWolTransport();

  @override
  Future<void> sendDatagram(
    Uint8List payload,
    InternetAddress target,
    int port,
  ) async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
      socket.broadcastEnabled = true;
      final int sent = socket.send(payload, target, port);
      if (sent <= 0) {
        throw SocketException(
          'Failed to send UDP WoL packet to ${target.address}:$port',
        );
      }
    } finally {
      socket?.close();
    }
  }
}

/// Subnet / directed-broadcast Wake-on-LAN sender.
class WolBroadcaster {
  final WolUdpTransport _transport;

  const WolBroadcaster({WolUdpTransport? transport})
      : _transport = transport ?? const RawSocketWolTransport();

  /// Builds and broadcasts a WoL magic packet to [broadcastIps] (or derived
  /// subnet broadcast + `255.255.255.255` from [targetIp]).
  Future<WolDispatchResult> sendWake({
    required String mac,
    String targetIp = '',
    String? broadcastIp,
    int port = 9,
    String secureOn = '',
    int burstCount = 1,
    bool allowWanBroadcast = false,
    Duration burstInterval = const Duration(milliseconds: 25),
  }) async {
    final Stopwatch sw = Stopwatch()..start();
    final String? normMac = NetworkValidators.normalizeMac(mac);
    if (normMac == null) {
      return WolDispatchResult(
        success: false,
        mac: mac,
        targets: const <String>[],
        port: port,
        burstCount: 0,
        latencyMs: sw.elapsedMilliseconds,
        error: 'Invalid MAC address format',
      );
    }
    if (!NetworkValidators.isValidPort(port)) {
      return WolDispatchResult(
        success: false,
        mac: normMac,
        targets: const <String>[],
        port: port,
        burstCount: 0,
        latencyMs: sw.elapsedMilliseconds,
        error: 'Invalid UDP port (must be 1..65535)',
      );
    }

    final Uint8List packet;
    try {
      packet = buildWolMagicPacket(normMac, secureOn: secureOn);
    } catch (e) {
      return WolDispatchResult(
        success: false,
        mac: normMac,
        targets: const <String>[],
        port: port,
        burstCount: 0,
        latencyMs: sw.elapsedMilliseconds,
        error: e.toString(),
      );
    }

    final Set<String> targetStrings = <String>{};
    if (broadcastIp != null && broadcastIp.trim().isNotEmpty) {
      final String cleanBcast = broadcastIp.trim();
      if (!validateBroadcastIpv4(cleanBcast, allowWan: allowWanBroadcast)) {
        return WolDispatchResult(
          success: false,
          mac: normMac,
          targets: const <String>[],
          port: port,
          burstCount: 0,
          latencyMs: sw.elapsedMilliseconds,
          error: 'Invalid or restricted IPv4 broadcast address: $cleanBcast',
        );
      }
      targetStrings.add(cleanBcast);
    } else {
      targetStrings.add('255.255.255.255');
      if (targetIp.trim().isNotEmpty &&
          NetworkValidators.isValidIpv4(targetIp.trim())) {
        final String directed = NetworkValidators.deriveBroadcastIp(targetIp);
        if (validateBroadcastIpv4(directed, allowWan: allowWanBroadcast)) {
          targetStrings.add(directed);
        }
      }
    }

    final int clampedBurst = burstCount.clamp(1, 5);
    final List<String> sentTargets = targetStrings.toList(growable: false);

    try {
      for (int b = 0; b < clampedBurst; b++) {
        for (final String ipStr in sentTargets) {
          final InternetAddress addr = InternetAddress(ipStr);
          await _transport.sendDatagram(packet, addr, port);
        }
        if (b + 1 < clampedBurst && burstInterval > Duration.zero) {
          await Future<void>.delayed(burstInterval);
        }
      }
      return WolDispatchResult(
        success: true,
        mac: normMac,
        targets: sentTargets,
        port: port,
        burstCount: clampedBurst,
        latencyMs: sw.elapsedMilliseconds,
      );
    } catch (e) {
      return WolDispatchResult(
        success: false,
        mac: normMac,
        targets: sentTargets,
        port: port,
        burstCount: clampedBurst,
        latencyMs: sw.elapsedMilliseconds,
        error: e.toString(),
      );
    }
  }
}
