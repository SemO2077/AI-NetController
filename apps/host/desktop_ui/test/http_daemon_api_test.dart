import 'dart:convert';
import 'dart:io';

import 'package:ainet_host_ui/api/daemon_api.dart';
import 'package:ainet_host_ui/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late HttpDaemonApi api;
  bool hitlEnabled = true;
  final receivedAuthHeaders = <String?>[];
  final receivedActions = <Map<String, Object?>>[];
  final receivedHitlResolutions = <Map<String, Object?>>[];

  setUp(() async {
    hitlEnabled = true;
    receivedAuthHeaders.clear();
    receivedActions.clear();
    receivedHitlResolutions.clear();

    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      receivedAuthHeaders.add(req.headers.value(HttpHeaders.authorizationHeader));
      final bodyText = await utf8.decoder.bind(req).join();
      final body = bodyText.isEmpty
          ? const <String, Object?>{}
          : (jsonDecode(bodyText) as Map).cast<String, Object?>();

      void sendJson(int status, Map<String, Object?> json) {
        req.response.statusCode = status;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(json));
      }

      if (req.method == 'GET' && req.uri.path == '/api/daemon/state') {
        sendJson(200, <String, Object?>{
          'success': true,
          'daemon': <String, Object?>{
            'hostname': 'LAB-PC',
            'localIp': '192.168.10.5',
            'port': 8765,
            'isRunning': true,
            'captureFps': 60,
            'connectedClientsCount': 1,
            'cpuPercent': 21.5,
            'cpuCores': 8,
            'ramPercent': 48.0,
            'ramUsedGb': 15.4,
            'ramTotalGb': 32.0,
            'securityProfile': 'zero_trust',
            'pairingPin': '654123',
            'pinIssuedAt': 1700000000,
            'pinTtlSeconds': 900,
            'wsUri': 'wss://192.168.10.5:8765',
            'requireTls': true,
          },
        });
      } else if (req.method == 'POST' && req.uri.path == '/api/daemon/action') {
        receivedActions.add(body);
        sendJson(200, <String, Object?>{
          'success': true,
          'daemon': <String, Object?>{
            'hostname': 'LAB-PC',
            'isRunning': true,
            'targetFps': body['fps'] ?? 60,
            'securityProfile': body['profile'] ?? 'balanced',
          },
        });
      } else if (req.method == 'GET' && req.uri.path == '/api/setup/info') {
        sendJson(200, <String, Object?>{
          'success': true,
          'setup': <String, Object?>{
            'hostname': 'LAB-PC',
            'localIp': '192.168.10.5',
            'daemonPort': 8765,
            'pairingPin': '654123',
            'ainetPairUri':
                'ainet://pair?proto=wss&host=192.168.10.5&port=8765&pin=654123',
            'daemonOnline': true,
          },
        });
      } else if (req.method == 'GET' && req.uri.path == '/api/hitl/pending') {
        if (!hitlEnabled) {
          sendJson(404, <String, Object?>{'error': 'Not found'});
        } else {
          sendJson(200, <String, Object?>{
            'success': true,
            'pending': <Object?>[
              <String, Object?>{
                'approvalId': 'hitl-42',
                'command': 'powershell -Command Stop-Service Spooler',
                'reason': 'Service management requires host approval',
                'createdAt': 1700000000,
                'expiresAt': 1700000030,
              },
            ],
          });
        }
      } else if (req.method == 'POST' && req.uri.path == '/api/hitl/resolve') {
        receivedHitlResolutions.add(body);
        sendJson(200, <String, Object?>{'success': true});
      } else if (req.method == 'GET' && req.uri.path == '/api/update/status') {
        sendJson(200, <String, Object?>{
          'success': true,
          'agentVersion': 'v0.130.0',
          'agentReachable': true,
          'latestRelease': <String, Object?>{
            'tag': 'v0.131.0',
            'channel': 'stable',
            'verification': <String, Object?>{'ed25519Status': 'valid'},
          },
          'components': <Object?>[
            <String, Object?>{
              'id': 'cst-host-agent',
              'currentVersion': 'v0.130.0',
              'latestVersion': 'v0.131.0',
              'status': 'available',
              'sha256': 'deadbeef',
            },
          ],
        });
      } else if (req.method == 'POST' && req.uri.path == '/api/update/check') {
        sendJson(200, <String, Object?>{
          'success': true,
          'agentReachable': true,
          'agentVersion': 'v0.130.0',
          'latestRelease': <String, Object?>{
            'tag': 'v0.132.0',
            'verification': <String, Object?>{'ed25519Status': 'valid'},
          },
          'checkedComponents': <Object?>[
            <String, Object?>{
              'id': 'cst-host-agent',
              'status': 'available',
              'latestVersion': 'v0.132.0',
            },
          ],
        });
      } else if (req.method == 'POST' && req.uri.path == '/api/update/execute') {
        sendJson(502, <String, Object?>{
          'success': false,
          'updateStatus': 'error',
          'error': 'Ed25519 signature invalid',
          'logs': <String>['[SECURITY] Verification failed'],
        });
      } else {
        sendJson(404, <String, Object?>{'error': 'Unknown route'});
      }

      await req.response.close();
    });

    api = HttpDaemonApi(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
      controlToken: 'test-token',
    );
  });

  tearDown(() async {
    api.dispose();
    await server.close(force: true);
  });

  test('parses daemon state, setup info, actions, HITL, and updates over HTTP',
      () async {
    final state = await api.getDaemonState();
    expect(state.hostname, 'LAB-PC');
    expect(state.captureFps, 60);
    expect(state.securityProfile, SecurityProfile.zeroTrust);
    expect(state.pinIssuedAt, 1700000000);
    expect(state.pinTtlSeconds, 900);
    expect(receivedAuthHeaders.first, 'Bearer test-token');

    final setup = await api.getSetupInfo();
    expect(setup.pairingPin, '654123');
    expect(setup.ainetPairUri, contains('pin=654123'));

    final afterAction = await api.sendDaemonAction(
      'set_target_fps',
      const <String, Object?>{'fps': 120},
    );
    expect(afterAction.targetFps, 120);
    expect(receivedActions.single['action'], 'set_target_fps');

    final pending = await api.getPendingApprovals();
    expect(pending, hasLength(1));
    expect(pending.single.approvalId, 'hitl-42');
    expect(pending.single.deadline, 1700000030);

    final resolved = await api.resolveApproval('hitl-42', approved: true);
    expect(resolved, isTrue);
    expect(receivedHitlResolutions.single, <String, Object?>{
      'approvalId': 'hitl-42',
      'approved': true,
    });

    hitlEnabled = false;
    expect(await api.getPendingApprovals(), isEmpty);

    final status = await api.getUpdateStatus();
    expect(status.agentVersion, 'v0.130.0');
    expect(status.latestTag, 'v0.131.0');
    expect(status.verification.isValid, isTrue);
    expect(status.updateAvailable, isTrue);

    final checked = await api.checkForUpdates();
    expect(checked.latestTag, 'v0.132.0');
    expect(checked.updateAvailable, isTrue);

    final execRes = await api.executeUpdate();
    expect(execRes.success, isFalse);
    expect(execRes.error, 'Ed25519 signature invalid');
    expect(execRes.logs, contains('[SECURITY] Verification failed'));
  });
}
