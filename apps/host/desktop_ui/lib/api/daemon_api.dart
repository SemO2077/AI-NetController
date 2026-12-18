import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/models.dart';

/// Exception raised when the daemon control API cannot be reached or returns an
/// unexpected HTTP error.
class DaemonApiException implements Exception {
  const DaemonApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => statusCode != null
      ? 'DaemonApiException($statusCode): $message'
      : 'DaemonApiException: $message';
}

/// Abstract client for the Host Daemon's local HTTP control API
/// (`http://127.0.0.1:3000/api/*`).
///
/// The UI programs exclusively against this interface so it has zero coupling
/// to daemon internals and can be widget-tested with a deterministic fake.
abstract class DaemonApi {
  Uri get baseUri;

  /// `GET /api/daemon/state` -> `{success, daemon}`.
  Future<DaemonState> getDaemonState();

  /// `POST /api/daemon/action` -> `{success, daemon}`.
  Future<DaemonState> sendDaemonAction(
    String action, [
    Map<String, Object?> payload = const {},
  ]);

  /// `GET /api/setup/info` -> `{success, setup}`.
  Future<SetupInfo> getSetupInfo();

  /// `GET /api/hitl/pending` -> `{success, pending: [...]}`.
  ///
  /// Returns an empty list if the server does not yet expose the HITL route
  /// (HTTP 404).
  Future<List<PendingApproval>> getPendingApprovals();

  /// `POST /api/hitl/resolve` with `{approvalId, approved}`.
  Future<bool> resolveApproval(String approvalId, {required bool approved});

  /// `GET /api/update/status` -> condensed Host Agent update inventory.
  Future<UpdateStatus> getUpdateStatus();

  /// `POST /api/update/check` -> triggers remote manifest check and returns
  /// updated inventory.
  Future<UpdateStatus> checkForUpdates();

  /// `POST /api/update/execute` -> triggers verified Host Agent self-update.
  Future<UpdateExecuteResult> executeUpdate({
    String componentId = 'cst-host-agent',
    bool force = false,
  });

  /// Releases underlying sockets/resources.
  void dispose();
}

/// Real `dart:io` HTTP implementation of [DaemonApi].
///
/// Uses `dart:io`'s built-in [HttpClient] directly so the app avoids external
/// HTTP package dependencies. Loopback (`127.0.0.1` / `localhost`) requests are
/// trusted by the daemon without auth headers; an optional [controlToken] can
/// still be supplied if pointed at a token-gated listener.
class HttpDaemonApi implements DaemonApi {
  HttpDaemonApi({
    Uri? baseUri,
    this.controlToken,
    this.timeout = const Duration(seconds: 5),
    this.updateTimeout = const Duration(seconds: 45),
    HttpClient? httpClient,
  })  : baseUri = baseUri ?? Uri.parse('http://127.0.0.1:3000'),
        _client = httpClient ?? HttpClient() {
    _client.connectionTimeout = timeout;
    _client.idleTimeout = const Duration(seconds: 15);
  }

  @override
  final Uri baseUri;

  final String? controlToken;
  final Duration timeout;
  final Duration updateTimeout;
  final HttpClient _client;
  bool _disposed = false;

  Uri _endpoint(String path) => baseUri.resolve(path);

  Future<({int statusCode, Map<String, Object?> body})> _request(
    String method,
    String path, {
    Map<String, Object?>? jsonBody,
    Duration? requestTimeout,
  }) async {
    if (_disposed) {
      throw const DaemonApiException('HTTP client has been disposed');
    }
    final uri = _endpoint(path);
    final effectiveTimeout = requestTimeout ?? timeout;
    try {
      final req = await _client
          .openUrl(method, uri)
          .timeout(effectiveTimeout);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (controlToken != null && controlToken!.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $controlToken');
      }
      if (jsonBody != null) {
        final bytes = utf8.encode(jsonEncode(jsonBody));
        req.headers.contentType = ContentType.json;
        req.headers.contentLength = bytes.length;
        req.add(bytes);
      }
      final resp = await req.close().timeout(effectiveTimeout);
      final raw = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(effectiveTimeout);

      Map<String, Object?> decoded = const {};
      if (raw.trim().isNotEmpty) {
        final parsed = jsonDecode(raw);
        if (parsed is Map) {
          decoded = parsed.map((k, v) => MapEntry(k.toString(), v));
        }
      }
      return (statusCode: resp.statusCode, body: decoded);
    } on TimeoutException {
      throw DaemonApiException('Request timed out ($method $path)');
    } on SocketException catch (e) {
      throw DaemonApiException('Daemon unreachable at $baseUri: ${e.message}');
    } on FormatException catch (e) {
      throw DaemonApiException('Invalid JSON from $path: ${e.message}');
    } on HttpException catch (e) {
      throw DaemonApiException('HTTP error on $path: ${e.message}');
    }
  }

  void _ensureOk(int statusCode, Map<String, Object?> body, String path) {
    if (statusCode >= 200 && statusCode < 300) return;
    final err = body['error']?.toString();
    if (statusCode == 401) {
      throw DaemonApiException(
        err != null && err.isNotEmpty
            ? 'Unauthorized (401): $err'
            : 'Unauthorized (401): supply a valid Control Token or PIN in Settings.',
        statusCode: statusCode,
      );
    }
    if (statusCode == 429) {
      throw DaemonApiException(
        err != null && err.isNotEmpty
            ? 'Rate limited (429): $err'
            : 'Rate limited (429): loopback request quota reached; retrying shortly.',
        statusCode: statusCode,
      );
    }
    throw DaemonApiException(
      err != null && err.isNotEmpty ? err : 'HTTP $statusCode from $path',
      statusCode: statusCode,
    );
  }

  @override
  Future<DaemonState> getDaemonState() async {
    final res = await _request('GET', '/api/daemon/state');
    _ensureOk(res.statusCode, res.body, '/api/daemon/state');
    return DaemonState.fromJson(res.body['daemon'] ?? res.body);
  }

  @override
  Future<DaemonState> sendDaemonAction(
    String action, [
    Map<String, Object?> payload = const {},
  ]) async {
    final res = await _request(
      'POST',
      '/api/daemon/action',
      jsonBody: <String, Object?>{'action': action, ...payload},
    );
    _ensureOk(res.statusCode, res.body, '/api/daemon/action');
    return DaemonState.fromJson(res.body['daemon'] ?? res.body);
  }

  @override
  Future<SetupInfo> getSetupInfo() async {
    final res = await _request('GET', '/api/setup/info');
    _ensureOk(res.statusCode, res.body, '/api/setup/info');
    return SetupInfo.fromJson(res.body['setup'] ?? res.body);
  }

  @override
  Future<List<PendingApproval>> getPendingApprovals() async {
    final res = await _request('GET', '/api/hitl/pending');
    if (res.statusCode == 404 || res.statusCode == 501) {
      return const [];
    }
    _ensureOk(res.statusCode, res.body, '/api/hitl/pending');
    final raw = res.body['pending'];
    if (raw is! List) return const [];
    return raw
        .map(PendingApproval.fromJson)
        .where((p) => p.approvalId.isNotEmpty)
        .toList(growable: false);
  }

  @override
  Future<bool> resolveApproval(
    String approvalId, {
    required bool approved,
  }) async {
    final res = await _request(
      'POST',
      '/api/hitl/resolve',
      jsonBody: <String, Object?>{
        'approvalId': approvalId,
        'approved': approved,
      },
    );
    if (res.statusCode == 404) return false;
    _ensureOk(res.statusCode, res.body, '/api/hitl/resolve');
    return res.body['success'] != false;
  }

  @override
  Future<UpdateStatus> getUpdateStatus() async {
    final res = await _request('GET', '/api/update/status');
    _ensureOk(res.statusCode, res.body, '/api/update/status');
    return UpdateStatus.fromJson(res.body);
  }

  @override
  Future<UpdateStatus> checkForUpdates() async {
    final res = await _request(
      'POST',
      '/api/update/check',
      jsonBody: const <String, Object?>{},
      requestTimeout: updateTimeout,
    );
    _ensureOk(res.statusCode, res.body, '/api/update/check');
    return UpdateStatus.fromJson(res.body);
  }

  @override
  Future<UpdateExecuteResult> executeUpdate({
    String componentId = 'cst-host-agent',
    bool force = false,
  }) async {
    final res = await _request(
      'POST',
      '/api/update/execute',
      jsonBody: <String, Object?>{
        'componentId': componentId,
        'force': force,
      },
      requestTimeout: updateTimeout,
    );
    // The daemon returns structured JSON on 409/501/502/503 too.
    if (res.body.containsKey('success') ||
        res.body.containsKey('updateStatus') ||
        res.body.containsKey('error')) {
      return UpdateExecuteResult.fromJson(res.body);
    }
    _ensureOk(res.statusCode, res.body, '/api/update/execute');
    return UpdateExecuteResult.fromJson(res.body);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _client.close(force: true);
  }
}
