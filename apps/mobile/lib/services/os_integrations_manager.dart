import 'dart:async';
import 'dart:io';
import 'package:ainet_core/wol.dart' as core_wol;
import 'package:flutter/foundation.dart';
import 'package:quick_actions/quick_actions.dart';
import '../security/network_validators.dart';

export 'package:ainet_core/wol.dart' show WolDispatchResult;

/// Advanced OS Integrations & Wake-on-LAN Manager
/// ---------------------------------------------------------------------
/// Capabilities:
/// 1. RFC 826 Gratuitous ARP builder & 102-Byte IEEE 802.3 UDP Magic Packet (Ports 7 and 9)
/// 2. Android Quick Settings & Launcher Shortcuts (quick_actions)

/// Re-exported from `package:ainet_core/wol.dart` ([core_wol.WolDispatchResult]).

class OsIntegrationsManager {
  static final OsIntegrationsManager instance = OsIntegrationsManager._internal();
  OsIntegrationsManager._internal();

  final QuickActions _quickActions = const QuickActions();
  bool _isInitialized = false;

  /// Callback hook when launcher shortcut or QS tile is triggered
  Function(String actionType)? onQuickActionTriggered;

  /// Initializes Quick Actions listeners
  Future<void> initialize({Function(String actionType)? onAction}) async {
    if (onAction != null) {
      onQuickActionTriggered = onAction;
    }
    if (_isInitialized) return;

    try {
      await _quickActions.initialize((String shortcutType) {
        if (kDebugMode) {
          debugPrint('Quick Action triggered: $shortcutType');
        }
        onQuickActionTriggered?.call(shortcutType);
      });

      await _quickActions.setShortcutItems([
        const ShortcutItem(
          type: 'action_wake_pc',
          localizedTitle: 'Wake PC (WoL)',
          icon: 'ic_launcher',
        ),
        const ShortcutItem(
          type: 'action_panic_kill',
          localizedTitle: 'Emergency Lock',
          icon: 'ic_launcher',
        ),
        const ShortcutItem(
          type: 'action_scan_fleet',
          localizedTitle: 'Scan LAN Fleet',
          icon: 'ic_launcher',
        ),
        const ShortcutItem(
          type: 'action_open_terminal',
          localizedTitle: 'Remote Shell',
          icon: 'ic_launcher',
        ),
      ]);
    } catch (e) {
      debugPrint('QuickActions init error: $e');
    }

    _isInitialized = true;
  }

  /// Detaches a previously registered quick action callback when the UI screen disposes.
  void clearQuickActionHandler(Function(String actionType) handler) {
    if (identical(onQuickActionTriggered, handler)) {
      onQuickActionTriggered = null;
    }
  }

  // =====================================================================
  // RFC 826 GRATUITOUS ARP (WoWLAN ROUTER CACHE INJECTION)
  // =====================================================================

  /// Builds a 28-byte RFC 826 ARP Reply Packet.
  /// Purpose: Inject target PC's MAC mapping into wireless router's ARP table
  /// before broadcasting Magic Packet, forcing AP to unicast/multicast 802.11 frames.
  Uint8List buildGratuitousArpPacket({
    required String targetMac,
    required String targetIp,
    required String routerIp,
  }) =>
      core_wol.buildGratuitousArpPacket(
        targetMac: targetMac,
        targetIp: targetIp,
        routerIp: routerIp,
      );

  /// Broadcasts a standard 102-byte Wake-on-LAN Magic Packet (`6x 0xFF + 16x MAC`)
  /// across global broadcast and directed subnet broadcast (or [customBroadcastIp]).
  Future<bool> sendGratuitousArpAndWake({
    required String targetMac,
    required String targetIp,
    required String routerIp,
    int port = 9,
    String? customBroadcastIp,
    int burstCount = 1,
    bool sendBothPorts = true,
  }) async {
    final core_wol.WolDispatchResult result = await sendWakePacketDetailed(
      targetMac: targetMac,
      targetIp: targetIp,
      routerIp: routerIp,
      port: port,
      customBroadcastIp: customBroadcastIp,
      burstCount: burstCount,
      sendBothPorts: sendBothPorts,
    );
    return result.success;
  }

  /// Sends `1..5` staggered (25ms) 102-byte Wake-on-LAN Magic Packet bursts,
  /// honoring [customBroadcastIp] if it is a valid IPv4 address or falling back
  /// to `255.255.255.255` plus directed `/24` subnet broadcast, and returns a
  /// detailed [WolDispatchResult] with elapsed latency.
  Future<core_wol.WolDispatchResult> sendWakePacketDetailed({
    required String targetMac,
    String targetIp = '',
    String routerIp = '',
    int port = 9,
    String? customBroadcastIp,
    int burstCount = 1,
    bool sendBothPorts = true,
    bool sendGratuitousArp = true,
  }) async {
    final Stopwatch stopwatch = Stopwatch()..start();
    final int safeBurstCount = burstCount.clamp(1, 5);
    final Uint8List? macBytes = NetworkValidators.parseMacBytes(targetMac);
    final String normalizedMac =
        NetworkValidators.normalizeMac(targetMac) ?? targetMac.trim();

    if (macBytes == null || !NetworkValidators.isValidPort(port)) {
      stopwatch.stop();
      final String reason = macBytes == null
          ? 'Invalid MAC address ($targetMac)'
          : 'Invalid UDP port ($port)';
      debugPrint('WoL aborted: $reason');
      return core_wol.WolDispatchResult(
        success: false,
        mac: normalizedMac,
        targets: const <String>[],
        port: port,
        burstCount: safeBurstCount,
        latencyMs: stopwatch.elapsedMilliseconds,
        error: reason,
      );
    }

    // Build target broadcast list: honor custom IPv4 override when valid,
    // otherwise fall back to global broadcast + directed /24 subnet broadcast.
    final List<String> targetIps = <String>[];
    final String trimmedOverride = customBroadcastIp?.trim() ?? '';
    if (trimmedOverride.isNotEmpty &&
        NetworkValidators.isValidIpv4(trimmedOverride)) {
      targetIps.add(trimmedOverride);
    } else {
      targetIps.add('255.255.255.255');
      final String subnetSeed = NetworkValidators.isValidIpv4(targetIp)
          ? targetIp.trim()
          : routerIp.trim();
      if (NetworkValidators.isValidIpv4(subnetSeed)) {
        final String directed = NetworkValidators.deriveBroadcastIp(subnetSeed);
        if (directed != '255.255.255.255') {
          targetIps.add(directed);
        }
      }
    }

    // Generate standard 102-byte Magic Packet: 6x 0xFF + 16x MAC
    final Uint8List magicPacket = core_wol.buildWolMagicPacket(targetMac);

    final List<int> ports = (sendBothPorts && port != 7)
        ? <int>[port, 7]
        : <int>[port];

    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? socketSub;
    Completer<void>? writeReady;
    final List<String> sentTargets = <String>[];
    String? lastSocketError;
    try {
      final RawDatagramSocket udpSocket =
          await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket = udpSocket;
      udpSocket.broadcastEnabled = true;
      socketSub = udpSocket.listen((RawSocketEvent event) {
        if (event == RawSocketEvent.write) {
          final completer = writeReady;
          if (completer != null && !completer.isCompleted) {
            completer.complete();
          }
        }
      });

      Future<int> sendWithWriteWait(InternetAddress addr, int targetPort) async {
        int sent = udpSocket.send(magicPacket, addr, targetPort);
        if (sent > 0) return sent;
        final completer = Completer<void>();
        writeReady = completer;
        udpSocket.writeEventsEnabled = true;
        await completer.future.timeout(
          const Duration(milliseconds: 25),
          onTimeout: () {},
        );
        if (identical(writeReady, completer)) {
          writeReady = null;
        }
        return udpSocket.send(magicPacket, addr, targetPort);
      }

      for (int burst = 0; burst < safeBurstCount; burst++) {
        if (burst > 0) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
        for (final String target in targetIps) {
          final InternetAddress addr = InternetAddress(target);
          for (final int targetPort in ports) {
            try {
              final int sent = await sendWithWriteWait(addr, targetPort);
              if (sent > 0 && !sentTargets.contains(target)) {
                sentTargets.add(target);
              }
            } catch (e) {
              lastSocketError = e.toString();
            }
          }
        }
      }

      stopwatch.stop();
      final bool ok = sentTargets.isNotEmpty;
      return core_wol.WolDispatchResult(
        success: ok,
        mac: normalizedMac,
        targets: List<String>.unmodifiable(sentTargets),
        port: port,
        burstCount: safeBurstCount,
        latencyMs: stopwatch.elapsedMilliseconds,
        error: ok
            ? null
            : (lastSocketError ?? 'No WoL broadcast packets could be sent'),
      );
    } catch (e) {
      stopwatch.stop();
      debugPrint('WoL packet broadcast error: $e');
      return core_wol.WolDispatchResult(
        success: false,
        mac: normalizedMac,
        targets: List<String>.unmodifiable(sentTargets),
        port: port,
        burstCount: safeBurstCount,
        latencyMs: stopwatch.elapsedMilliseconds,
        error: e.toString(),
      );
    } finally {
      await socketSub?.cancel();
      socket?.close();
    }
  }
}
