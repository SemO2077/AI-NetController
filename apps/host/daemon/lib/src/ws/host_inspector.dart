/// Local host diagnostics, network adapter discovery, and safe installed-app discovery.
/// Pure-Dart replacement for Python `psutil` / `ai_host_companion.py` host probes.
library;

import 'dart:io';

import 'package:ainet_core/ai.dart' show AppCandidate;
import 'package:path/path.dart' as p;

class AdapterSnapshot {
  const AdapterSnapshot({
    required this.name,
    required this.ipv4,
    this.mac = '',
  });

  final String name;
  final String ipv4;
  final String mac;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'ipv4': ipv4,
        'mac': mac,
      };
}

class HostInspector {
  static String? _cachedLanIp;
  static int _cachedLanIpAtMs = 0;
  static List<AdapterSnapshot>? _cachedAdapters;
  static int _cachedAdaptersAtMs = 0;
  static List<AppCandidate>? _cachedApps;
  static int _cachedAppsAtMs = 0;

  static Future<String> detectPrimaryLanIp() async {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_cachedLanIp != null && (nowMs - _cachedLanIpAtMs) < 30000) {
      return _cachedLanIp!;
    }
    String best = '127.0.0.1';
    try {
      final List<NetworkInterface> ifaces = await NetworkInterface.list(
        includeLoopback: false,
        includeLinkLocal: false,
        type: InternetAddressType.IPv4,
      );
      for (final NetworkInterface iface in ifaces) {
        final String low = iface.name.toLowerCase();
        final bool virtual = low.contains('vethernet') ||
            low.contains('wsl') ||
            low.contains('docker') ||
            low.contains('vmware') ||
            low.contains('virtualbox') ||
            low.contains('tailscale');
        for (final InternetAddress addr in iface.addresses) {
          final String ip = addr.address;
          if (ip.startsWith('169.254.') || ip == '0.0.0.0') continue;
          if (!virtual) {
            best = ip;
            break;
          }
          if (best == '127.0.0.1') {
            best = ip;
          }
        }
        if (best != '127.0.0.1' && !virtual) break;
      }
    } catch (_) {}
    _cachedLanIp = best;
    _cachedLanIpAtMs = nowMs;
    return best;
  }

  static Future<List<AdapterSnapshot>> sampleActiveAdapters({
    bool forceRefresh = false,
  }) async {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!forceRefresh &&
        _cachedAdapters != null &&
        (nowMs - _cachedAdaptersAtMs) < 15000) {
      return _cachedAdapters!;
    }
    final List<AdapterSnapshot> out = <AdapterSnapshot>[];
    try {
      final List<NetworkInterface> ifaces = await NetworkInterface.list(
        includeLoopback: false,
        includeLinkLocal: false,
        type: InternetAddressType.IPv4,
      );
      for (final NetworkInterface iface in ifaces) {
        for (final InternetAddress addr in iface.addresses) {
          if (addr.address.startsWith('169.254.')) continue;
          out.add(AdapterSnapshot(name: iface.name, ipv4: addr.address));
        }
      }
    } catch (_) {}
    if (out.isEmpty) {
      out.add(const AdapterSnapshot(name: 'Loopback', ipv4: '127.0.0.1'));
    }
    _cachedAdapters = List<AdapterSnapshot>.unmodifiable(out);
    _cachedAdaptersAtMs = nowMs;
    return _cachedAdapters!;
  }

  /// Discovers common installed Windows / POSIX applications (browsers, editors, terminals, media).
  static List<AppCandidate> discoverInstalledApps({
    String? category,
    bool forceRefresh = false,
  }) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    List<AppCandidate>? base = (!forceRefresh &&
            _cachedApps != null &&
            (nowMs - _cachedAppsAtMs) < 60000)
        ? _cachedApps
        : null;
    if (base == null) {
      base = _scanInstalledApps();
      _cachedApps = List<AppCandidate>.unmodifiable(base);
      _cachedAppsAtMs = nowMs;
    }
    if (category == null || category.isEmpty) {
      return base;
    }
    final String catLow = category.toLowerCase();
    return base
        .where((AppCandidate a) => a.category == catLow)
        .toList(growable: false);
  }

  static List<AppCandidate> _scanInstalledApps() {
    final List<AppCandidate> found = <AppCandidate>[];
    final Set<String> seenIds = <String>{};

    void checkCandidate(
      String id,
      String name,
      String cat,
      List<String> candidatePaths, {
      List<String> aliases = const <String>[],
    }) {
      for (final String path in candidatePaths) {
        if (path.isEmpty) continue;
        if (File(path).existsSync()) {
          if (seenIds.add(id)) {
            found.add(AppCandidate(
              id: id,
              name: name,
              category: cat,
              executable: path,
              source: aliases.isNotEmpty ? aliases.join(',') : 'filesystem',
            ));
          }
          return;
        }
      }
    }

    if (Platform.isWindows) {
      final String pf = Platform.environment['ProgramFiles'] ?? r'C:\Program Files';
      final String pf86 =
          Platform.environment['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)';
      final String local = Platform.environment['LOCALAPPDATA'] ?? '';
      final String windir = Platform.environment['WINDIR'] ?? r'C:\Windows';

      checkCandidate(
        'edge',
        'Microsoft Edge',
        'browser',
        <String>[
          p.join(pf86, 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
          p.join(pf, 'Microsoft', 'Edge', 'Application', 'msedge.exe'),
        ],
        aliases: const <String>['msedge', 'microsoft edge'],
      );
      checkCandidate(
        'chrome',
        'Google Chrome',
        'browser',
        <String>[
          p.join(pf, 'Google', 'Chrome', 'Application', 'chrome.exe'),
          p.join(pf86, 'Google', 'Chrome', 'Application', 'chrome.exe'),
          if (local.isNotEmpty)
            p.join(local, 'Google', 'Chrome', 'Application', 'chrome.exe'),
        ],
        aliases: const <String>['google chrome'],
      );
      checkCandidate(
        'firefox',
        'Mozilla Firefox',
        'browser',
        <String>[
          p.join(pf, 'Mozilla Firefox', 'firefox.exe'),
          p.join(pf86, 'Mozilla Firefox', 'firefox.exe'),
        ],
        aliases: const <String>['mozilla firefox'],
      );
      checkCandidate(
        'brave',
        'Brave Browser',
        'browser',
        <String>[
          p.join(pf, 'BraveSoftware', 'Brave-Browser', 'Application', 'brave.exe'),
          if (local.isNotEmpty)
            p.join(local, 'BraveSoftware', 'Brave-Browser', 'Application', 'brave.exe'),
        ],
        aliases: const <String>['brave browser'],
      );
      checkCandidate(
        'vscode',
        'Visual Studio Code',
        'editor',
        <String>[
          if (local.isNotEmpty)
            p.join(local, 'Programs', 'Microsoft VS Code', 'Code.exe'),
          p.join(pf, 'Microsoft VS Code', 'Code.exe'),
        ],
        aliases: const <String>['code', 'vs code'],
      );
      checkCandidate(
        'notepad',
        'Notepad',
        'editor',
        <String>[p.join(windir, 'System32', 'notepad.exe')],
      );
      checkCandidate(
        'wt',
        'Windows Terminal',
        'terminal',
        <String>[
          if (local.isNotEmpty)
            p.join(local, 'Microsoft', 'WindowsApps', 'wt.exe'),
        ],
        aliases: const <String>['terminal', 'windows terminal'],
      );
      checkCandidate(
        'powershell',
        'Windows PowerShell',
        'terminal',
        <String>[
          p.join(windir, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
        ],
        aliases: const <String>['ps', 'pwsh'],
      );
      checkCandidate(
        'cmd',
        'Command Prompt',
        'terminal',
        <String>[p.join(windir, 'System32', 'cmd.exe')],
        aliases: const <String>['command prompt'],
      );
      checkCandidate(
        'explorer',
        'File Explorer',
        'utility',
        <String>[p.join(windir, 'explorer.exe')],
        aliases: const <String>['files', 'file explorer'],
      );
      checkCandidate(
        'calc',
        'Calculator',
        'utility',
        <String>[p.join(windir, 'System32', 'calc.exe')],
      );
      checkCandidate(
        'vlc',
        'VLC Media Player',
        'media',
        <String>[
          p.join(pf, 'VideoLAN', 'VLC', 'vlc.exe'),
          p.join(pf86, 'VideoLAN', 'VLC', 'vlc.exe'),
        ],
      );
    }

    return found;
  }

  /// Collects lightweight host health snapshot without blocking shells.
  static Map<String, dynamic> collectHealthSnapshot({
    required int uptimeSec,
    required double captureFps,
    required int connectedClients,
  }) {
    final int rssBytes = ProcessInfo.currentRss;
    return <String, dynamic>{
      'hostname': Platform.localHostname,
      'os': Platform.operatingSystem,
      'os_version': Platform.operatingSystemVersion,
      'cpu_cores': Platform.numberOfProcessors,
      'process_rss_mb': double.parse((rssBytes / (1024 * 1024)).toStringAsFixed(1)),
      'uptime_sec': uptimeSec,
      'capture_fps': captureFps,
      'connected_clients': connectedClients,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    };
  }
}
