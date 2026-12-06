/// Mobile adapter over `package:ainet_core/security.dart`.
///
/// Delegates IP/host/port/MAC/WebSocket validators to [core_sec.NetworkValidators]
/// and command risk inspection to the authoritative [core_sec.CommandAstFirewall].
library;

import 'dart:typed_data';

import 'package:ainet_core/security.dart' as core_sec;

export 'package:ainet_core/security.dart'
    show
        CommandAstFirewall,
        CommandRiskLevel,
        FirewallInspectionResult,
        LanHostValidationResult,
        UrlValidationResult,
        isAllowedAgentTargetIp,
        isPrivateOrSpecialIp,
        validateExternalHttpUrl,
        validateExternalHttpUrlSyntax,
        validateLanAgentHost;

/// Strict input validation, normalization, and HITL security inspection utilities.
class NetworkValidators {
  static String sanitizeLabel(String raw, {int maxLength = 48}) =>
      core_sec.NetworkValidators.sanitizeLabel(raw, maxLength: maxLength);

  static bool isValidIpOrHost(String raw) =>
      core_sec.NetworkValidators.isValidIpOrHost(raw);

  static bool isValidIpv4(String raw) =>
      core_sec.NetworkValidators.isValidIpv4(raw);

  static bool isValidPort(int? port) =>
      core_sec.NetworkValidators.isValidPort(port);

  /// Normalizes a MAC address into `AA:BB:CC:DD:EE:FF` or returns null if invalid.
  static String? normalizeMac(String raw) =>
      core_sec.NetworkValidators.normalizeMac(raw);

  static Uint8List? parseMacBytes(String raw) =>
      core_sec.NetworkValidators.parseMacBytes(raw);

  /// Computes a private-network directed broadcast address when [ip] is IPv4,
  /// falling back to `255.255.255.255`.
  static String deriveBroadcastIp(String ip) =>
      core_sec.NetworkValidators.deriveBroadcastIp(ip);

  /// Validates and builds a WebSocket URI, rejecting non-ws/wss schemes.
  static Uri buildWebSocketUri(String host, int port, {bool useTls = false}) =>
      core_sec.NetworkValidators.buildWebSocketUri(
        host,
        port,
        useTls: useTls,
      );

  /// Returns a risk reason string if [command] matches destructive / elevated-risk
  /// patterns requiring explicit HITL confirmation (or biometric gate if enabled).
  static String? inspectCommandRisk(String command) {
    if (command.trim().isEmpty) return null;
    final core_sec.FirewallInspectionResult result =
        core_sec.CommandAstFirewall.inspectAndSanitize(
      command,
      isWindows: true,
    );
    return result.isSafe ? null : result.reason;
  }
}
