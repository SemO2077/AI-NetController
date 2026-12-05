import 'dart:io';
import 'dart:typed_data';

import 'package:ainet_core/wol.dart';
import 'package:test/test.dart';

class _FakeWolTransport implements WolUdpTransport {
  final List<({Uint8List payload, InternetAddress target, int port})> sent =
      <({Uint8List payload, InternetAddress target, int port})>[];

  @override
  Future<void> sendDatagram(
    Uint8List payload,
    InternetAddress target,
    int port,
  ) async {
    sent.add((payload: payload, target: target, port: port));
  }
}

void main() {
  group('Wake-on-LAN Magic Packet & Subnet Broadcast', () {
    test('builds 102B magic packet and 108B SecureOn packet', () {
      final Uint8List pkt = buildWolMagicPacket('AA:BB:CC:DD:EE:FF');
      expect(pkt.length, 102);
      for (int i = 0; i < 6; i++) {
        expect(pkt[i], 0xFF);
      }
      for (int rep = 0; rep < 16; rep++) {
        expect(
          pkt.sublist(6 + rep * 6, 12 + rep * 6),
          orderedEquals(<int>[0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]),
        );
      }

      final Uint8List pktSec = buildWolMagicPacket(
        '11-22-33-44-55-66',
        secureOn: '010203040506',
      );
      expect(pktSec.length, 108);
      expect(
        pktSec.sublist(102, 108),
        orderedEquals(<int>[1, 2, 3, 4, 5, 6]),
      );

      expect(() => buildWolMagicPacket('00:00:00:00:00:00'), throwsArgumentError);
      expect(() => buildWolMagicPacket('FF:FF:FF:FF:FF:FF'), throwsArgumentError);
    });

    test('validates broadcast IPv4 and derives /24 directed targets', () {
      expect(validateBroadcastIpv4('255.255.255.255'), isTrue);
      expect(validateBroadcastIpv4('192.168.1.255'), isTrue);
      expect(validateBroadcastIpv4('10.0.0.255'), isTrue);
      expect(validateBroadcastIpv4('172.16.5.255'), isTrue);
      expect(validateBroadcastIpv4('127.0.0.255'), isFalse);
      expect(validateBroadcastIpv4('224.0.0.1'), isFalse);
      expect(validateBroadcastIpv4('8.8.8.255'), isFalse);

      final List<String> targets = deriveBroadcastTargets(<String>[
        '127.0.0.1',
        '169.254.1.2',
        '192.168.10.42',
        '192.168.10.99',
      ]);
      expect(
        targets,
        orderedEquals(<String>['255.255.255.255', '192.168.10.255']),
      );
    });

    test('WolBroadcaster sends burst to global + subnet broadcast', () async {
      final _FakeWolTransport transport = _FakeWolTransport();
      final WolBroadcaster broadcaster = WolBroadcaster(transport: transport);
      final WolDispatchResult res = await broadcaster.sendWake(
        mac: 'aa:bb:cc:dd:ee:01',
        targetIp: '192.168.50.12',
        burstCount: 2,
        burstInterval: Duration.zero,
      );
      expect(res.success, isTrue);
      expect(res.targets, unorderedEquals(<String>['255.255.255.255', '192.168.50.255']));
      expect(transport.sent.length, 4);
      expect(transport.sent.first.payload.length, 102);
    });
  });

  group('Persistent WolScheduleEngine', () {
    test('persists schedules atomically and fires once per matching minute', () async {
      final Directory tmp =
          Directory.systemTemp.createTempSync('ainet_wol_sched_');
      try {
        final _FakeWolTransport transport = _FakeWolTransport();
        final WolScheduleEngine engine = WolScheduleEngine(
          storageFile: File('${tmp.path}${Platform.pathSeparator}wol_schedules.json'),
          broadcaster: WolBroadcaster(transport: transport),
        );

        engine.upsertSchedule(
          const WolSchedule(
            id: 'morning-wake',
            name: 'Morning Workstation',
            time: '08:30',
            days: <String>['mon', 'fri'],
            mac: 'aa:bb:cc:dd:ee:11',
            broadcastIp: '192.168.1.255',
            port: 9,
          ),
        );
        expect(engine.loadSchedules().length, 1);

        // Non-matching day (Tuesday 2026-12-08) -> 0 fires
        final DateTime tuesday = DateTime(2026, 12, 8, 8, 30);
        expect((await engine.evaluateTick(tuesday)), isEmpty);

        // Matching Monday 2026-12-07 08:30 -> fires once, deduplicates 2nd tick in same minute
        final DateTime monday = DateTime(2026, 12, 7, 8, 30);
        final List<WolDispatchResult> first = await engine.evaluateTick(monday);
        expect(first.length, 1);
        expect(first.first.success, isTrue);
        expect(transport.sent.length, 1);

        final List<WolDispatchResult> dup = await engine.evaluateTick(monday);
        expect(dup, isEmpty);
        expect(transport.sent.length, 1);
      } finally {
        tmp.deleteSync(recursive: true);
      }
    });
  });
}
