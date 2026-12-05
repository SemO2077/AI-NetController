import 'package:meta/meta.dart';

/// Parsed SemVer 2.0.0 version with prerelease precedence support.
@immutable
class SemVer implements Comparable<SemVer> {
  static final RegExp _semverRe = RegExp(
    r'^[vV]?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+([0-9A-Za-z.-]+))?$',
  );

  final int major;
  final int minor;
  final int patch;
  final List<String> prerelease;
  final String? buildMetadata;

  const SemVer({
    required this.major,
    required this.minor,
    required this.patch,
    this.prerelease = const <String>[],
    this.buildMetadata,
  });

  static SemVer? tryParse(String raw) {
    final Match? m = _semverRe.firstMatch(raw.trim());
    if (m == null) return null;
    final int major = int.parse(m.group(1)!);
    final int minor = int.parse(m.group(2)!);
    final int patch = int.parse(m.group(3)!);
    final String? preRaw = m.group(4);
    final List<String> pre = (preRaw == null || preRaw.isEmpty)
        ? const <String>[]
        : preRaw.split('.').where((String s) => s.isNotEmpty).toList(growable: false);
    return SemVer(
      major: major,
      minor: minor,
      patch: patch,
      prerelease: pre,
      buildMetadata: m.group(5),
    );
  }

  static SemVer parse(String raw) {
    final SemVer? parsed = tryParse(raw);
    if (parsed == null) {
      throw FormatException('Invalid SemVer 2.0.0 string: "$raw"');
    }
    return parsed;
  }

  bool get isPrerelease => prerelease.isNotEmpty;

  @override
  int compareTo(SemVer other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);

    if (prerelease.isEmpty && other.prerelease.isEmpty) return 0;
    if (prerelease.isEmpty) return 1; // stable > prerelease
    if (other.prerelease.isEmpty) return -1;

    final int minLen = prerelease.length < other.prerelease.length
        ? prerelease.length
        : other.prerelease.length;
    for (int i = 0; i < minLen; i++) {
      final String a = prerelease[i];
      final String b = other.prerelease[i];
      final int? intA = int.tryParse(a);
      final int? intB = int.tryParse(b);
      if (intA != null && intB != null) {
        if (intA != intB) return intA.compareTo(intB);
      } else if (intA != null) {
        return -1; // numeric < non-numeric per SemVer 2.0.0 §11.4.3
      } else if (intB != null) {
        return 1;
      } else {
        final int cmp = a.compareTo(b);
        if (cmp != 0) return cmp;
      }
    }
    return prerelease.length.compareTo(other.prerelease.length);
  }

  bool operator <(SemVer other) => compareTo(other) < 0;
  bool operator <=(SemVer other) => compareTo(other) <= 0;
  bool operator >(SemVer other) => compareTo(other) > 0;
  bool operator >=(SemVer other) => compareTo(other) >= 0;

  @override
  bool operator ==(Object other) => other is SemVer && compareTo(other) == 0;

  @override
  int get hashCode =>
      Object.hash(major, minor, patch, Object.hashAll(prerelease));

  @override
  String toString() {
    final String core = '$major.$minor.$patch';
    final String pre = prerelease.isEmpty ? '' : '-${prerelease.join('.')}';
    final String build =
        (buildMetadata != null && buildMetadata!.isNotEmpty)
            ? '+$buildMetadata'
            : '';
    return '$core$pre$build';
  }
}

/// SemVer 2.0.0 prerelease-aware comparator returning `-1`, `0`, or `1`.
///
/// Examples: `0.130.0 > 0.130.0-beta.2 > 0.130.0-beta.1 > 0.120.0`.
int compareSemver(String aRaw, String bRaw) {
  final SemVer? a = SemVer.tryParse(aRaw);
  final SemVer? b = SemVer.tryParse(bRaw);
  if (a != null && b != null) {
    final int cmp = a.compareTo(b);
    return cmp < 0 ? -1 : (cmp > 0 ? 1 : 0);
  }
  final String ca = aRaw.trim().replaceFirst(RegExp(r'^[vV]'), '');
  final String cb = bRaw.trim().replaceFirst(RegExp(r'^[vV]'), '');
  final int cmp = ca.compareTo(cb);
  return cmp < 0 ? -1 : (cmp > 0 ? 1 : 0);
}
