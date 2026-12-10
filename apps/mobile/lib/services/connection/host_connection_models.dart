import 'dart:math';

import '../../constants/version.dart';

/// Result returned by an encrypted X25519 + ChaCha20-Poly1305 PIN pairing exchange.
class PairingResult {
  final String pairingToken;
  final String? certFingerprint;

  const PairingResult({
    required this.pairingToken,
    this.certFingerprint,
  });
}

/// Lifecycle phase of a persistent host connection.
enum HostConnectionPhase {
  disconnected,
  connecting,
  authenticating,
  securingVault,
  connected,
  reconnecting,
  authFailed,
}

/// Immutable status snapshot of a persistent host connection.
class HostConnectionSnapshot {
  final bool isConnecting;
  final bool isConnected;
  final bool isAuthenticated;
  final bool isVaultEstablished;
  final int? latencyMs;
  final String? errorMessage;
  final HostConnectionPhase phase;
  final int reconnectAttempt;
  final DateTime? connectedSince;
  final String? errorHint;
  final String? hostAppVersion;
  final int? hostProtocolVersion;
  final List<String> hostCapabilities;
  final String? versionSkewWarning;
  final bool isProtocolIncompatible;

  const HostConnectionSnapshot({
    this.isConnecting = false,
    this.isConnected = false,
    this.isAuthenticated = false,
    this.isVaultEstablished = false,
    this.latencyMs,
    this.errorMessage,
    this.phase = HostConnectionPhase.disconnected,
    this.reconnectAttempt = 0,
    this.connectedSince,
    this.errorHint,
    this.hostAppVersion,
    this.hostProtocolVersion,
    this.hostCapabilities = const <String>[],
    this.versionSkewWarning,
    this.isProtocolIncompatible = false,
  });
}

/// Derives an actionable human-readable troubleshooting tip from a transport
/// or handshake error string.
String? buildConnectionErrorHint(
  String? errorMessage, {
  int port = 8765,
  bool useTls = false,
}) {
  if (errorMessage == null || errorMessage.trim().isEmpty) return null;
  final String lower = errorMessage.toLowerCase();

  if (lower.contains('pairing secret required')) {
    return 'Enter the pairing secret or pair with the 6-digit PIN shown on the PC Host Agent before connecting.';
  }
  if (lower.contains('geofence') || lower.contains('subnet')) {
    return 'Host subnet geofence blocked this connection. Connect your phone to the same LAN/Wi-Fi subnet as the PC.';
  }
  if (lower.contains('blacklisted') ||
      lower.contains('rate limit') ||
      lower.contains('too many')) {
    return 'Host temporarily rate-limited this device after repeated failures. Wait briefly or restart the PC Host Agent.';
  }
  if (lower.contains('handshakeexception') ||
      lower.contains('bad certificate') ||
      lower.contains('certificate') ||
      lower.contains('x509') ||
      lower.contains('tls') ||
      lower.contains('ssl')) {
    return 'TLS certificate mismatch or untrusted cert. Re-pair the host to pin its new certificate, or toggle TLS in host settings.';
  }
  if (lower.contains('mutual cryptographic proof') ||
      lower.contains('auth') ||
      lower.contains('rejected') ||
      lower.contains('unauthorized') ||
      lower.contains('invalid secret') ||
      lower.contains('invalid token') ||
      lower.contains('origin not permitted')) {
    return 'Pairing secret mismatch. Re-pair this device using a fresh 6-digit PIN from the PC Host Agent.';
  }
  if (lower.contains('aead') ||
      lower.contains('downgrade') ||
      lower.contains('unencrypted') ||
      lower.contains('replay')) {
    return 'Encrypted vault check failed. Tap Reconnect for a fresh ECDH session or re-pair if the issue persists.';
  }
  if (lower.contains('connection refused') ||
      lower.contains('actively refused') ||
      lower.contains('errno = 111') ||
      lower.contains('errno = 10061')) {
    return 'Connection refused on port $port. Confirm the PC Host Agent is running and Windows Firewall allows TCP port $port.';
  }
  if (lower.contains('timed out') ||
      lower.contains('timeout') ||
      lower.contains('no route to host') ||
      lower.contains('network is unreachable') ||
      lower.contains('host is down') ||
      lower.contains('errno = 113') ||
      lower.contains('errno = 10060') ||
      lower.contains('errno = 10065')) {
    return 'Host did not respond on port $port. Check Wi-Fi, allow TCP port $port in Windows Firewall, or send Wake-on-LAN if the PC is asleep.';
  }
  if (lower.contains('failed host lookup') ||
      lower.contains('no such host') ||
      lower.contains('nodename nor servname')) {
    return 'Could not resolve host address. Verify the PC IP address or run LAN discovery again.';
  }
  if (lower.contains('heartbeat') ||
      lower.contains('watchdog') ||
      lower.contains('closed by host') ||
      lower.contains('connection reset') ||
      lower.contains('broken pipe') ||
      lower.contains('socket')) {
    return 'Connection dropped. Check Wi-Fi stability and confirm the PC Host Agent is still running on port $port.';
  }
  if (useTls) {
    return 'Verify the PC Host Agent is running with TLS on port $port, firewall allows TCP port $port, and the pairing secret matches.';
  }
  return 'Verify the PC Host Agent is running on port $port, Windows Firewall allows TCP port $port, and both devices share the same Wi-Fi/LAN.';
}

/// Computes snappy LAN reconnect backoff delay in milliseconds:
/// `500ms, 1s, 2s, 4s, 8s` (capped at 8s) scaled by [jitterFactor] (`0.8..1.2`).
int computeConnectionReconnectDelayMs(
  int attemptIndex, {
  double jitterFactor = 1.0,
}) {
  final int clampedAttempt =
      attemptIndex < 0 ? 0 : (attemptIndex > 4 ? 4 : attemptIndex);
  final int baseMs = min(8000, 500 * (1 << clampedAttempt));
  final double safeJitter =
      jitterFactor.isFinite ? jitterFactor.clamp(0.8, 1.2) : 1.0;
  return (baseMs * safeJitter).round();
}

int compareSemverParts(String a, String b) {
  List<int> parse(String s) {
    final clean = s.trim().replaceFirst(RegExp(r'^[vV]'), '').split('-').first;
    final parts = clean.split('.');
    return <int>[
      parts.isNotEmpty ? (int.tryParse(parts[0]) ?? 0) : 0,
      parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0,
      parts.length > 2 ? (int.tryParse(parts[2]) ?? 0) : 0,
    ];
  }

  final pa = parse(a);
  final pb = parse(b);
  for (int i = 0; i < 3; i++) {
    if (pa[i] != pb[i]) return pa[i].compareTo(pb[i]);
  }
  return 0;
}

({bool incompatible, String? warning}) evaluateHostVersionSkew({
  required String clientAppVersion,
  required int minSupportedHostProtocolVersion,
  String? hostAppVersion,
  int? hostProtocolVersion,
  int? hostMinProtocolVersion,
  String? hostMinCompatibleClient,
}) {
  if (hostMinProtocolVersion != null &&
      kProtocolVersion < hostMinProtocolVersion) {
    return (
      incompatible: true,
      warning:
          'Mobile app (protocol v$kProtocolVersion) is below host minimum (protocol v$hostMinProtocolVersion). Update AI NetController Mobile.',
    );
  }
  if (hostProtocolVersion != null &&
      hostProtocolVersion < minSupportedHostProtocolVersion) {
    return (
      incompatible: true,
      warning:
          'Host Agent (${hostAppVersion ?? 'protocol v$hostProtocolVersion'}) is too old for this app. Update the PC Host Agent.',
    );
  }
  if (hostMinCompatibleClient != null &&
      compareSemverParts(clientAppVersion, hostMinCompatibleClient) < 0) {
    return (
      incompatible: true,
      warning:
          'Mobile app v$clientAppVersion is below host minimum v$hostMinCompatibleClient. Please update the app.',
    );
  }
  if (hostAppVersion != null && hostAppVersion.isNotEmpty) {
    final cmp = compareSemverParts(hostAppVersion, clientAppVersion);
    if (cmp > 0) {
      return (
        incompatible: false,
        warning:
            'Host Agent v$hostAppVersion is newer than app v$clientAppVersion. Update app for full feature parity.',
      );
    }
    if (cmp < 0) {
      return (
        incompatible: false,
        warning:
            'Host Agent v$hostAppVersion is older than app v$clientAppVersion. Update Host Agent for new features.',
      );
    }
  }
  if (hostProtocolVersion != null && hostProtocolVersion != kProtocolVersion) {
    return (
      incompatible: false,
      warning:
          'Protocol version mismatch (host v$hostProtocolVersion vs app v$kProtocolVersion). Some features may degrade gracefully.',
    );
  }
  return (incompatible: false, warning: null);
}
