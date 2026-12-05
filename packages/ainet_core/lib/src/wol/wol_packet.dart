import 'dart:typed_data';

import '../security/network_validators.dart';

/// Builds a 102-byte (or 108-byte with 6-byte [secureOn]) IEEE 802.3
/// Wake-on-LAN Magic Packet: `6x 0xFF + 16x MAC (+ optional 6B SecureOn)`.
Uint8List buildWolMagicPacket(String mac, {String secureOn = ''}) {
  final Uint8List? macBytes = NetworkValidators.parseMacBytes(mac);
  if (macBytes == null) {
    throw ArgumentError.value(
      mac,
      'mac',
      'Invalid MAC address (must be 12 hex characters and not 00:00.. or FF:FF..)',
    );
  }

  final String cleanSecureOn =
      secureOn.replaceAll(RegExp(r'[^0-9A-Fa-f]'), '');
  if (cleanSecureOn.isNotEmpty && cleanSecureOn.length != 12) {
    throw ArgumentError.value(
      secureOn,
      'secureOn',
      'Invalid SecureOn password format (must be 12 hex characters)',
    );
  }

  final Uint8List packet = Uint8List(cleanSecureOn.isEmpty ? 102 : 108);
  for (int i = 0; i < 6; i++) {
    packet[i] = 0xFF;
  }
  for (int rep = 0; rep < 16; rep++) {
    final int offset = 6 + rep * 6;
    for (int j = 0; j < 6; j++) {
      packet[offset + j] = macBytes[j];
    }
  }
  if (cleanSecureOn.isNotEmpty) {
    for (int i = 0; i < 6; i++) {
      packet[102 + i] =
          int.parse(cleanSecureOn.substring(i * 2, i * 2 + 2), radix: 16);
    }
  }
  return packet;
}

/// Validates an IPv4 broadcast address for Wake-on-LAN dispatch.
///
/// Permits `255.255.255.255` and RFC 1918 private network broadcast addresses
/// unless [allowWan] is `true`. Rejects `0.x`, `127.x`, and multicast `224..239`.
bool validateBroadcastIpv4(String ipRaw, {bool allowWan = false}) {
  final String clean = ipRaw.trim();
  if (!NetworkValidators.isValidIpv4(clean)) return false;
  if (clean == '255.255.255.255') return true;

  final List<int> parts =
      clean.split('.').map(int.parse).toList(growable: false);
  final int a = parts[0];
  final int b = parts[1];
  if (a == 0 || a == 127 || (a >= 224 && a <= 239)) {
    return false;
  }
  if (allowWan) return true;
  return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168);
}

/// Derives deduplicated broadcast targets (`255.255.255.255` plus `/24`
/// directed broadcasts from [localIpv4Addresses]).
List<String> deriveBroadcastTargets(Iterable<String> localIpv4Addresses) {
  final Set<String> targets = <String>{'255.255.255.255'};
  for (final String rawIp in localIpv4Addresses) {
    final String clean = rawIp.trim();
    if (!NetworkValidators.isValidIpv4(clean)) continue;
    final List<int> octets =
        clean.split('.').map(int.parse).toList(growable: false);
    if (octets[0] == 127 ||
        octets[0] == 0 ||
        (octets[0] == 169 && octets[1] == 254)) {
      continue;
    }
    targets.add('${octets[0]}.${octets[1]}.${octets[2]}.255');
  }
  return targets.toList(growable: false);
}

/// Builds a 28-byte RFC 826 Gratuitous ARP Reply payload.
Uint8List buildGratuitousArpPacket({
  required String targetMac,
  required String targetIp,
  required String routerIp,
}) {
  final Uint8List? macBytes = NetworkValidators.parseMacBytes(targetMac);
  if (macBytes == null ||
      !NetworkValidators.isValidIpv4(targetIp) ||
      !NetworkValidators.isValidIpv4(routerIp)) {
    throw ArgumentError('Invalid MAC or IPv4 address for ARP construction.');
  }
  final List<int> ipBytes =
      targetIp.trim().split('.').map(int.parse).toList(growable: false);
  final List<int> routerBytes =
      routerIp.trim().split('.').map(int.parse).toList(growable: false);

  final Uint8List packet = Uint8List(28);
  final ByteData bd = ByteData.sublistView(packet);
  bd.setUint16(0, 0x0001, Endian.big); // Ethernet
  bd.setUint16(2, 0x0800, Endian.big); // IPv4
  bd.setUint8(4, 6);
  bd.setUint8(5, 4);
  bd.setUint16(6, 0x0002, Endian.big); // ARP Reply

  packet.setRange(8, 14, macBytes);
  packet.setRange(14, 18, ipBytes);
  for (int i = 18; i < 24; i++) {
    packet[i] = 0xFF;
  }
  packet.setRange(24, 28, routerBytes);
  return packet;
}
