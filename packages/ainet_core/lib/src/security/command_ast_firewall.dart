import 'dart:collection';
import 'dart:io';

import 'package:meta/meta.dart';

/// Three-tier security classification returned by [CommandAstFirewall].
enum CommandRiskLevel {
  safe('SAFE'),
  requiresBiometric('REQUIRES_BIOMETRIC'),
  blocked('BLOCKED');

  final String wireName;
  const CommandRiskLevel(this.wireName);
}

/// Result of inspecting and normalizing a shell command.
@immutable
class FirewallInspectionResult {
  final bool isAllowed;
  final CommandRiskLevel riskLevel;
  final String normalizedCommand;
  final String reason;

  const FirewallInspectionResult({
    required this.isAllowed,
    required this.riskLevel,
    required this.normalizedCommand,
    required this.reason,
  });

  bool get isSafe => isAllowed && riskLevel == CommandRiskLevel.safe;
  bool get requiresBiometric =>
      isAllowed && riskLevel == CommandRiskLevel.requiresBiometric;
  bool get isBlocked => !isAllowed || riskLevel == CommandRiskLevel.blocked;
}

/// Single authoritative Command AST Firewall matching `agent/command_ast_firewall.py`.
///
/// Mitigates shell obfuscation (carets, interstitial quotes/backticks, fullwidth
/// NFKC homoglyphs, Unicode dashes, `%COMSPEC%` / `%VAR:~...%`, `$IFS`),
/// Windows `cmd.exe` single-quote redirection bypasses, path traversal, encoded
/// PowerShell, LOLBins, .NET download cradles, and inline interpreters.
class CommandAstFirewall {
  static const int maxCacheEntries = 2048;
  static const int maxCachedCommandLength = 4096;

  static const Set<String> criticalCommands = <String>{
    'format',
    'format-volume',
    'diskpart',
    'rmdir',
    'rd',
    'del',
    'erase',
    'rm',
    'ri',
    'mkfs',
    'dd',
    'reg',
    'rp',
    'bcdedit',
    'drop',
    'truncate',
    'iptables',
    'netsh',
    'remove-item',
    'stop-process',
    'spps',
    'restart-computer',
    'stop-computer',
    'shutdown',
    'reboot',
    'poweroff',
    'init',
    'vssadmin',
    'cipher',
    'takeown',
    'icacls',
    'chmod',
    'chown',
    'kill',
    'killall',
    'pkill',
    'taskkill',
    'wmic',
    'sc',
    'rundll32',
    'regsvr32',
    'mshta',
    'certutil',
    'bitsadmin',
    'net',
    'net1',
    'schtasks',
    'wscript',
    'cscript',
    'set-executionpolicy',
    'add-mppreference',
    'invoke-webrequest',
    'iwr',
    'invoke-restmethod',
    'irm',
    'start-process',
    'saps',
    'set-content',
    'out-file',
    'tee-object',
    'wbadmin',
    'diskshadow',
    'wevtutil',
    'nltest',
    'dsquery',
    'procdump',
    'invoke-command',
    'icm',
    'sal',
    'new-alias',
    'curl',
    'wget',
    'makecab',
    'esentutl',
    'forfiles',
    'pcalua',
    'cmdkey',
    'vaultcmd',
    'msbuild',
    'installutil',
    'cmstp',
    'hh',
    'odbcconf',
    'mavinject',
    'control',
    'ftp',
    'tftp',
    'nc',
    'ncat',
    'socat',
    'ssh',
    'scp',
    'rsync',
    'start-bitstransfer',
    'add-type',
    'new-object',
    'invoke-wmimethod',
    'invoke-cimmethod',
    'new-service',
    'set-service',
    'add-content',
    'clear-eventlog',
    'remove-eventlog',
    'export-pfxcertificate',
    'sudo',
    'su',
    'pkexec',
    'arp',
    'route',
    'msiexec',
    'runas',
    'fsutil',
    'pnputil',
    'bcdboot',
    'regedit',
    'regedt32',
    'winrm',
    'winrs',
    'enter-pssession',
    'new-pssession',
    'stop-service',
    'restart-service',
    'set-itemproperty',
    'remove-itemproperty',
    'clear-content',
    'move-item',
    'shred',
    'wipefs',
    'fdisk',
    'parted',
    'useradd',
    'userdel',
    'usermod',
    'passwd',
    'visudo',
    'crontab',
    'systemctl',
    'insmod',
    'rmmod',
    'modprobe',
    'nft',
    'ufw',
    'copy',
    'xcopy',
    'robocopy',
    'move',
    'ren',
    'mklink',
    'setx',
    'attrib',
    'assoc',
    'ftype',
    'start',
    'explorer',
    'certreq',
    'expand',
    'subst',
  };

  static const Set<String> inlineExecInterpreters = <String>{
    'python',
    'python3',
    'py',
    'node',
    'perl',
    'ruby',
    'php',
    'powershell',
    'pwsh',
    'cmd',
    'bash',
    'sh',
    'zsh',
    'wsl',
  };

  static const Set<String> inlineExecFlags = <String>{
    '-c',
    '-e',
    '/c',
    '/k',
    '/r',
    '/e',
    '/enc',
    '-m',
    '-command',
    '-encodedcommand',
    '-enc',
    '-f',
    '-file',
  };

  static const Set<String> _safeInterpreterInfoFlags = <String>{
    '-v',
    '-vv',
    '--version',
    '-h',
    '--help',
    '/?',
  };

  static final RegExp _reCaret = RegExp(r'\^');
  static final RegExp _reInterstitialQuotes = RegExp(
    "(?<=[^\\s])[\"'`^]+(?=[^\\s])",
  );
  static final RegExp _reWhitespace = RegExp(r'\s+');
  static final RegExp _reHorizSpace = RegExp(r'[ \t]+');
  static final RegExp _reEvasionCaret = RegExp(r'\S\^\S');
  static final RegExp _reEvasionBacktick = RegExp(r'\S`\S');
  static final RegExp _reEnvSubstringSlice = RegExp(r'%[^%:\s]+:~[^%]*%');
  static final RegExp _reIfsEvasion = RegExp(r'\$\{?IFS\b', caseSensitive: false);
  static final RegExp _reDelayedOrPsEnv = RegExp(
    r'(?:![A-Za-z_][A-Za-z0-9_]*[:~!]|(?:\$\{?env:))',
    caseSensitive: false,
  );
  static final RegExp _reUnicodeInvisible = RegExp(
    r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufeff]',
  );
  static final RegExp _reUnicodeDashes =
      RegExp(r'[\u2010-\u2015\u2212\ufe58\ufe63\uff0d]');
  static final RegExp _reEncodedPowerShell = RegExp(
    r'(?:powershell|pwsh)(?:\.exe)?\b[^\r\n]*(?:\s+|(?=/))[-/](?:e|ec|en|enc|enco|encod|encode|encoded|encodedc|encodedco|encodedcom|encodedcomm|encodedcomma|encodedcomman|encodedcommand)\b',
    caseSensitive: false,
  );
  static final RegExp _reSubshellInjection = RegExp(
    r'\$\([^)]+\)|`[^`]+`|\b(?:iex|invoke-expression)\b|(?:^|\s)[&.]\s*\(',
    caseSensitive: false,
  );
  static final RegExp _reDotnetCradle = RegExp(
    r'\[(?:reflection\.assembly|system\.diagnostics\.process|scriptblock|system\.net\.webclient)\]|\b(?:frombase64string|downloadstring|downloadfile)\b',
    caseSensitive: false,
  );
  static final RegExp _reCmdDelayedExpansion = RegExp(
    r'\bcmd(?:\.exe)?\b[^\r\n]*(?:\s+|(?=/))/v\s*:\s*on\b',
    caseSensitive: false,
  );
  static final RegExp _reNoSpaceWinSwitch = RegExp(
    r'(?:^|[\s;|&()])(?:[^\s;|&()]*[/\\])?(?:cmd|powershell|pwsh)(?:\.exe)?/[a-z]',
    caseSensitive: false,
  );
  static final RegExp _reSegmentSplit = RegExp(r'(?:&&|\|\||[;|&()\r\n]+)');
  static final RegExp _reRedirection = RegExp(r'(?:^|\s|\S)(?:\d?>>?|<)(?!=)');
  static final RegExp _reSensitiveRedirectTarget = RegExp(
    r'(?:\\windows\\|system32|syswow64|/etc/|/usr/|/bin/|/sbin/|\.ssh|\\startup\\)',
    caseSensitive: false,
  );
  static final RegExp _reSafeEnvVars = RegExp(
    r'%(COMSPEC|SYSTEMROOT|WINDIR|TEMP|TMP|USERPROFILE|APPDATA|LOCALAPPDATA|PROGRAMFILES)%',
    caseSensitive: false,
  );
  static final RegExp _reQuoteCaretStrip = RegExp("[\"'`^]");
  static final RegExp _reRawTokenSplit = RegExp("[\\s/\\\\;|&(){}<>,=:\\r\\n\"'`^]+");
  static final RegExp _reDoubleQuotedLiterals = RegExp(r'"[^"]*"');
  static final RegExp _reQuotedLiterals = RegExp(r'"[^"]*"|' "'" r"[^']*'");

  static final LinkedHashMap<(bool, String), FirewallInspectionResult> _cache =
      LinkedHashMap<(bool, String), FirewallInspectionResult>();

  static void clearCache() => _cache.clear();

  /// Normalizes NFKC compatibility equivalents used in shell obfuscation
  /// (fullwidth ASCII `FF01..FF5E`, ideographic space `3000`, Unicode dashes).
  static String normalizeNfkcCompat(String input) {
    final StringBuffer sb = StringBuffer();
    for (int i = 0; i < input.length; i++) {
      final int cu = input.codeUnitAt(i);
      if (cu >= 0xFF01 && cu <= 0xFF5E) {
        sb.writeCharCode(cu - 0xFEE0);
      } else if (cu == 0x3000 || cu == 0x00A0) {
        sb.writeCharCode(0x20);
      } else if (cu == 0x2018 || cu == 0x2019) {
        sb.writeCharCode(0x27);
      } else if (cu == 0x201C || cu == 0x201D) {
        sb.writeCharCode(0x22);
      } else {
        sb.writeCharCode(cu);
      }
    }
    return _reUnicodeDashes.sub(sb.toString(), '-');
  }

  static Map<String, String> _defaultSafeWinEnvMap([
    Map<String, String>? envOverrides,
  ]) {
    final Map<String, String> env = envOverrides ?? Platform.environment;
    final String sysRoot =
        env['SystemRoot'] ?? env['WINDIR'] ?? r'C:\Windows';
    final String winDir =
        env['WINDIR'] ?? env['SystemRoot'] ?? r'C:\Windows';
    return <String, String>{
      'comspec': 'cmd.exe',
      'systemroot': sysRoot,
      'windir': winDir,
      if (env['TEMP'] != null) 'temp': env['TEMP']!,
      if (env['TMP'] != null) 'tmp': env['TMP']!,
      if (env['USERPROFILE'] != null) 'userprofile': env['USERPROFILE']!,
      if (env['APPDATA'] != null) 'appdata': env['APPDATA']!,
      if (env['LOCALAPPDATA'] != null) 'localappdata': env['LOCALAPPDATA']!,
      if (env['PROGRAMFILES'] != null) 'programfiles': env['PROGRAMFILES']!,
    };
  }

  /// Strips Windows `cmd.exe` carets, interstitial quotes/backticks,
  /// compatibility homoglyphs, and safe OS path environment variables.
  static String stripObfuscation(
    String rawCmd, {
    Map<String, String>? envOverrides,
  }) {
    final Map<String, String> envMap = _defaultSafeWinEnvMap(envOverrides);
    String cleaned = normalizeNfkcCompat(rawCmd.trim());

    cleaned = cleaned.replaceAllMapped(_reSafeEnvVars, (Match m) {
      return envMap[m.group(1)!.toLowerCase()] ?? m.group(0)!;
    });
    cleaned = cleaned.replaceAll(_reCaret, '');
    cleaned = cleaned.replaceAll(_reInterstitialQuotes, '');
    cleaned = cleaned.replaceAllMapped(_reSafeEnvVars, (Match m) {
      return envMap[m.group(1)!.toLowerCase()] ?? m.group(0)!;
    });
    cleaned = cleaned.replaceAll(_reHorizSpace, ' ');
    return cleaned.trim();
  }

  /// Strips shell quote-delimited literals before scanning for unquoted operators.
  ///
  /// On Windows `cmd.exe`, single quotes (`'`) are literal characters and NEVER
  /// suppress redirection (`>`) or chaining (`&`, `|`); only double quotes (`"`)
  /// are delimiters.
  static String stripShellQuotedLiterals(
    String cmd, {
    bool? isWindows,
  }) {
    final bool win = isWindows ?? Platform.isWindows;
    if (win) {
      return cmd.replaceAll(_reDoubleQuotedLiterals, ' ');
    }
    return cmd.replaceAll(_reQuotedLiterals, ' ');
  }

  /// Inspects [rawCmd] with bounded LRU caching (2048 entries, <= 4096 chars).
  static FirewallInspectionResult inspectAndSanitize(
    String rawCmd, {
    bool? isWindows,
    Map<String, String>? envOverrides,
  }) {
    final bool win = isWindows ?? Platform.isWindows;
    if (envOverrides == null && rawCmd.length <= maxCachedCommandLength) {
      final (bool, String) key = (win, rawCmd);
      final FirewallInspectionResult? cached = _cache.remove(key);
      if (cached != null) {
        _cache[key] = cached;
        return cached;
      }
      final FirewallInspectionResult fresh = _inspectUncached(
        rawCmd,
        isWindows: win,
      );
      if (_cache.length >= maxCacheEntries) {
        _cache.remove(_cache.keys.first);
      }
      _cache[key] = fresh;
      return fresh;
    }
    return _inspectUncached(
      rawCmd,
      isWindows: win,
      envOverrides: envOverrides,
    );
  }

  static FirewallInspectionResult _inspectUncached(
    String rawCmd, {
    required bool isWindows,
    Map<String, String>? envOverrides,
  }) {
    if (_reUnicodeInvisible.hasMatch(rawCmd)) {
      return const FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: '',
        reason: 'Control character or invisible Unicode injection detected.',
      );
    }

    final String nfkcRaw = normalizeNfkcCompat(rawCmd);

    if (_reEnvSubstringSlice.hasMatch(rawCmd) ||
        _reEnvSubstringSlice.hasMatch(nfkcRaw)) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: nfkcRaw.trim(),
        reason:
            'Environment variable substring slicing evasion (%VAR:~...%) is prohibited.',
      );
    }

    if (_reIfsEvasion.hasMatch(nfkcRaw)) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: nfkcRaw.trim(),
        reason: 'Internal field separator (\$IFS) evasion is prohibited.',
      );
    }

    final String cleaned = stripObfuscation(rawCmd, envOverrides: envOverrides);
    if (cleaned.isEmpty) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: cleaned,
        reason: 'Empty command sequence.',
      );
    }

    final String unobfuscatedScan = cleaned.replaceAll(_reQuoteCaretStrip, '');
    final String singleLineCleaned =
        cleaned.replaceAll(_reWhitespace, ' ').trim();

    final List<String> tokens;
    try {
      tokens = _splitShellTokens(singleLineCleaned, posix: !isWindows);
    } on FormatException catch (e) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: singleLineCleaned,
        reason: 'Syntax parsing failure (Malformed shell tokens): ${e.message}',
      );
    }

    if (tokens.isEmpty) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: singleLineCleaned,
        reason: 'Empty command sequence.',
      );
    }

    final String primaryToken = tokens[0].toLowerCase();
    if (primaryToken.contains('..') ||
        unobfuscatedScan.contains('../') ||
        unobfuscatedScan.contains(r'..\')) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: singleLineCleaned,
        reason: 'Path traversal pattern (..) detected.',
      );
    }

    if (_reEncodedPowerShell.hasMatch(cleaned) ||
        _reEncodedPowerShell.hasMatch(unobfuscatedScan)) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: singleLineCleaned,
        reason: 'Encoded PowerShell command (-EncodedCommand) is prohibited.',
      );
    }

    if (_reCmdDelayedExpansion.hasMatch(cleaned) ||
        _reCmdDelayedExpansion.hasMatch(unobfuscatedScan)) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: singleLineCleaned,
        reason: 'Delayed cmd expansion (/V:ON) obfuscation is prohibited.',
      );
    }

    final String unquotedOutside = stripShellQuotedLiterals(
      singleLineCleaned,
      isWindows: isWindows,
    );
    final bool hasRedirection = _reRedirection.hasMatch(unquotedOutside);
    if (hasRedirection && _reSensitiveRedirectTarget.hasMatch(unobfuscatedScan)) {
      return FirewallInspectionResult(
        isAllowed: false,
        riskLevel: CommandRiskLevel.blocked,
        normalizedCommand: singleLineCleaned,
        reason: 'Shell redirection to a sensitive system path is prohibited.',
      );
    }

    if (_reNoSpaceWinSwitch.hasMatch(cleaned) ||
        _reNoSpaceWinSwitch.hasMatch(unobfuscatedScan)) {
      return FirewallInspectionResult(
        isAllowed: true,
        riskLevel: CommandRiskLevel.requiresBiometric,
        normalizedCommand: singleLineCleaned,
        reason:
            'No-space Windows interpreter switch (e.g. cmd/c or powershell/c) requires biometric confirmation.',
      );
    }

    if (_reDotnetCradle.hasMatch(cleaned) ||
        _reDotnetCradle.hasMatch(unobfuscatedScan)) {
      return FirewallInspectionResult(
        isAllowed: true,
        riskLevel: CommandRiskLevel.requiresBiometric,
        normalizedCommand: singleLineCleaned,
        reason:
            '.NET reflection or memory download cradle requires biometric confirmation.',
      );
    }

    if (_reDelayedOrPsEnv.hasMatch(nfkcRaw) ||
        _reDelayedOrPsEnv.hasMatch(unobfuscatedScan)) {
      return FirewallInspectionResult(
        isAllowed: true,
        riskLevel: CommandRiskLevel.requiresBiometric,
        normalizedCommand: singleLineCleaned,
        reason:
            'Dynamic environment expansion (!VAR! or \$env:) requires operator approval.',
      );
    }

    if (_reSubshellInjection.hasMatch(cleaned) ||
        _reSubshellInjection.hasMatch(unobfuscatedScan)) {
      return FirewallInspectionResult(
        isAllowed: true,
        riskLevel: CommandRiskLevel.requiresBiometric,
        normalizedCommand: singleLineCleaned,
        reason:
            'Dynamic subshell or Invoke-Expression evaluation requires operator approval.',
      );
    }

    if (_reEvasionCaret.hasMatch(nfkcRaw) ||
        _reInterstitialQuotes.hasMatch(nfkcRaw) ||
        _reEvasionBacktick.hasMatch(nfkcRaw)) {
      return FirewallInspectionResult(
        isAllowed: true,
        riskLevel: CommandRiskLevel.requiresBiometric,
        normalizedCommand: singleLineCleaned,
        reason: 'Command contained character evasion artifacts (^, `, or quotes).',
      );
    }

    for (final String sourceStr in <String>[singleLineCleaned, unobfuscatedScan]) {
      for (final String sub in sourceStr.toLowerCase().split(_reRawTokenSplit)) {
        if (sub.isEmpty) continue;
        final String baseCmd = sub.split('.').first;
        if (criticalCommands.contains(sub) ||
            criticalCommands.contains(baseCmd)) {
          return FirewallInspectionResult(
            isAllowed: true,
            riskLevel: CommandRiskLevel.requiresBiometric,
            normalizedCommand: singleLineCleaned,
            reason:
                "Critical administrative command '$sub' requires biometric confirmation.",
          );
        }
      }
    }

    final List<List<String>> segmentsToScan = <List<String>>[tokens];
    for (final String seg in singleLineCleaned.split(_reSegmentSplit)) {
      final String trimmedSeg = seg.trim();
      if (trimmedSeg.isEmpty) continue;
      List<String> segTokens;
      try {
        segTokens = _splitShellTokens(trimmedSeg, posix: !isWindows);
      } on FormatException {
        segTokens = trimmedSeg.split(RegExp(r'\s+'));
      }
      if (segTokens.isNotEmpty) {
        segmentsToScan.add(segTokens);
      }
    }

    for (final List<String> segTokens in segmentsToScan) {
      for (int idx = 0; idx < segTokens.length; idx++) {
        final String cleanTok = _trimEdges(segTokens[idx], '"\'`(){};|&');
        final String normalizedPath = cleanTok.replaceAll('\\', '/');
        final String exeName = normalizedPath.split('/').last.toLowerCase();
        final String baseName = exeName.split('.').first;
        if (inlineExecInterpreters.contains(baseName)) {
          final List<String> trailing = segTokens
              .sublist(idx + 1)
              .map((String t) => _trimEdges(t, '"\'`(){};|&').toLowerCase())
              .where((String t) => t.isNotEmpty)
              .toList(growable: false);
          if (trailing.isNotEmpty &&
              trailing.every(_safeInterpreterInfoFlags.contains)) {
            continue;
          }
          for (final String normFlag in trailing) {
            final bool isCombinedShort = normFlag.length >= 2 &&
                normFlag.startsWith('-') &&
                !normFlag.startsWith('--') &&
                normFlag
                    .substring(1)
                    .split('')
                    .any((String ch) => ch == 'c' || ch == 'e' || ch == 'm' || ch == 'f');
            final bool isPsPrefix =
                (baseName == 'powershell' || baseName == 'pwsh') &&
                    (normFlag.startsWith('-') || normFlag.startsWith('/')) &&
                    normFlag.length >= 3 &&
                    const <String>['command', 'encodedcommand', 'file'].any(
                      (String full) => full.startsWith(normFlag.substring(1)),
                    );
            if (inlineExecFlags.contains(normFlag) ||
                isCombinedShort ||
                isPsPrefix) {
              return FirewallInspectionResult(
                isAllowed: true,
                riskLevel: CommandRiskLevel.requiresBiometric,
                normalizedCommand: singleLineCleaned,
                reason:
                    "Inline code execution via '$baseName $normFlag' requires biometric confirmation.",
              );
            }
          }
          if (trailing.isNotEmpty) {
            return FirewallInspectionResult(
              isAllowed: true,
              riskLevel: CommandRiskLevel.requiresBiometric,
              normalizedCommand: singleLineCleaned,
              reason:
                  "Script execution via interpreter '$baseName' requires biometric confirmation.",
            );
          }
        }
      }
    }

    if (hasRedirection) {
      return FirewallInspectionResult(
        isAllowed: true,
        riskLevel: CommandRiskLevel.requiresBiometric,
        normalizedCommand: singleLineCleaned,
        reason: 'Shell I/O redirection requires biometric confirmation.',
      );
    }

    if (cleaned.contains('\n') || cleaned.contains('\r')) {
      return FirewallInspectionResult(
        isAllowed: true,
        riskLevel: CommandRiskLevel.requiresBiometric,
        normalizedCommand: singleLineCleaned,
        reason: 'Multi-line shell execution requires biometric confirmation.',
      );
    }

    return FirewallInspectionResult(
      isAllowed: true,
      riskLevel: CommandRiskLevel.safe,
      normalizedCommand: singleLineCleaned,
      reason: 'Command passed AST validation.',
    );
  }

  static String _trimEdges(String input, String chars) {
    int start = 0;
    int end = input.length;
    while (start < end && chars.contains(input[start])) {
      start++;
    }
    while (end > start && chars.contains(input[end - 1])) {
      end--;
    }
    return input.substring(start, end);
  }

  /// Splits shell words similar to Python `shlex.split(..., posix=posix)`.
  static List<String> _splitShellTokens(String input, {required bool posix}) {
    final List<String> tokens = <String>[];
    final StringBuffer current = StringBuffer();
    bool hasToken = false;
    String? quote;

    for (int i = 0; i < input.length; i++) {
      final String ch = input[i];
      if (quote != null) {
        if (posix && quote == '"' && ch == '\\') {
          if (i + 1 >= input.length) {
            throw const FormatException('No escaped character');
          }
          final String next = input[i + 1];
          if (next == '"' || next == '\\' || next == r'$' || next == '`') {
            current.write(next);
            i++;
          } else {
            current.write(ch);
          }
          continue;
        }
        if (ch == quote) {
          quote = null;
          hasToken = true;
        } else {
          current.write(ch);
          hasToken = true;
        }
        continue;
      }

      if (posix && ch == '\\') {
        if (i + 1 >= input.length) {
          throw const FormatException('No escaped character');
        }
        current.write(input[i + 1]);
        hasToken = true;
        i++;
        continue;
      }

      if (ch == '"' || (posix && ch == "'")) {
        quote = ch;
        hasToken = true;
        continue;
      }

      if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
        if (hasToken) {
          tokens.add(current.toString());
          current.clear();
          hasToken = false;
        }
        continue;
      }

      current.write(ch);
      hasToken = true;
    }

    if (quote != null) {
      throw const FormatException('No closing quotation');
    }
    if (hasToken) {
      tokens.add(current.toString());
    }
    return tokens;
  }
}

extension on RegExp {
  String sub(String input, String replacement) =>
      input.replaceAll(this, replacement);
}
