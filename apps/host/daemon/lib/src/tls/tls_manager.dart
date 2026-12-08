/// Pure-Dart zero-config ECDSA P-256 TLS (`wss://`) certificate generator,
/// ASN.1/DER X.509 v3 encoder/inspector, SHA-256 fingerprint pinning, and
/// `dart:io` [SecurityContext] manager.
///
/// Mirrors `agent/tls_manager.py` semantics without OpenSSL or Python subprocesses.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto_pkg;
import 'package:path/path.dart' as p;

/// Result of ensuring a TLS certificate on disk.
class TlsCertMaterial {
  const TlsCertMaterial({
    required this.certPath,
    required this.keyPath,
    required this.fingerprintSha256Hex,
    required this.certPem,
    required this.keyPem,
    required this.sanIps,
    required this.notBefore,
    required this.notAfter,
  });

  final String certPath;
  final String keyPath;
  final String fingerprintSha256Hex;
  final String certPem;
  final String keyPem;
  final List<String> sanIps;
  final DateTime notBefore;
  final DateTime notAfter;

  int get daysRemaining {
    final int secs = notAfter.difference(DateTime.now().toUtc()).inSeconds;
    return secs <= 0 ? 0 : secs ~/ 86400;
  }

  Map<String, dynamic> toInfoJson() => <String, dynamic>{
        'valid': true,
        'fingerprint': fingerprintSha256Hex,
        'not_before': notBefore.toIso8601String(),
        'not_after': notAfter.toIso8601String(),
        'days_remaining': daysRemaining,
        'san_ips': sanIps,
      };
}

/// Manages SAN-bound ECDSA P-256 TLS server certificates and [SecurityContext].
class TlsManager {
  /// Ensures a valid ECDSA P-256 cert/key PEM pair exists in [certDir]
  /// (or uses `AI_TLS_CERT`/`AI_TLS_KEY` / `CST_TLS_CERT`/`CST_TLS_KEY` env vars).
  static Future<TlsCertMaterial> ensureCertificate({
    required Directory certDir,
    Iterable<String> extraIps = const <String>[],
    String? hostnameOverride,
    Map<String, String>? environment,
    Random? random,
  }) async {
    final Map<String, String> env = environment ?? Platform.environment;
    final String? envCert = env['AI_TLS_CERT'] ?? env['CST_TLS_CERT'];
    final String? envKey = env['AI_TLS_KEY'] ?? env['CST_TLS_KEY'];
    if (envCert != null &&
        envKey != null &&
        envCert.trim().isNotEmpty &&
        envKey.trim().isNotEmpty &&
        File(envCert).existsSync() &&
        File(envKey).existsSync()) {
      final String certPem = File(envCert).readAsStringSync();
      final String keyPem = File(envKey).readAsStringSync();
      final _ParsedCertInfo? info = _inspectCertPem(certPem);
      return TlsCertMaterial(
        certPath: envCert,
        keyPath: envKey,
        fingerprintSha256Hex: computeFingerprintFromPem(certPem),
        certPem: certPem,
        keyPem: keyPem,
        sanIps: info?.sanIps ?? const <String>[],
        notBefore: info?.notBefore ?? DateTime.now().toUtc(),
        notAfter: info?.notAfter ?? DateTime.now().toUtc().add(const Duration(days: 365)),
      );
    }

    if (!certDir.existsSync()) {
      certDir.createSync(recursive: true);
    }

    final String certPath = p.join(certDir.path, 'tls_cert.pem');
    final String keyPath = p.join(certDir.path, 'tls_key.pem');

    final Set<String> allIps = await detectLocalSanIps();
    for (final String ip in extraIps) {
      final String trimmed = ip.trim();
      if (trimmed.isNotEmpty) allIps.add(trimmed);
    }

    if (File(certPath).existsSync() && File(keyPath).existsSync()) {
      final String certPem = File(certPath).readAsStringSync();
      final String keyPem = File(keyPath).readAsStringSync();
      final _ParsedCertInfo? existing = _validateExistingPair(
        certPem: certPem,
        keyPem: keyPem,
        requiredIps: allIps,
      );
      if (existing != null) {
        return TlsCertMaterial(
          certPath: certPath,
          keyPath: keyPath,
          fingerprintSha256Hex: existing.fingerprintHex,
          certPem: certPem,
          keyPem: keyPem,
          sanIps: existing.sanIps,
          notBefore: existing.notBefore,
          notAfter: existing.notAfter,
        );
      }
    }

    final String hostname =
        (hostnameOverride ?? Platform.localHostname).trim().isEmpty
            ? 'ai-netcontroller-host'
            : (hostnameOverride ?? Platform.localHostname).trim();

    final ({
      String certPem,
      String keyPem,
      String fingerprintHex,
      DateTime notBefore,
      DateTime notAfter,
      List<String> sanIps,
    }) generated = generateSelfSignedEcdsaP256(
      hostname: hostname,
      sanIps: allIps.toList()..sort(),
      random: random,
    );

    _atomicWriteString(keyPath, generated.keyPem);
    _atomicWriteString(certPath, generated.certPem);

    return TlsCertMaterial(
      certPath: certPath,
      keyPath: keyPath,
      fingerprintSha256Hex: generated.fingerprintHex,
      certPem: generated.certPem,
      keyPem: generated.keyPem,
      sanIps: generated.sanIps,
      notBefore: generated.notBefore,
      notAfter: generated.notAfter,
    );
  }

  /// Builds a `dart:io` [SecurityContext] configured with the ensured ECDSA P-256 cert.
  static Future<({SecurityContext context, TlsCertMaterial material})>
      buildServerSecurityContext({
    required Directory certDir,
    Iterable<String> extraIps = const <String>[],
    String? hostnameOverride,
    Map<String, String>? environment,
    Random? random,
  }) async {
    final TlsCertMaterial mat = await ensureCertificate(
      certDir: certDir,
      extraIps: extraIps,
      hostnameOverride: hostnameOverride,
      environment: environment,
      random: random,
    );
    final SecurityContext ctx = SecurityContext(withTrustedRoots: false);
    ctx.useCertificateChainBytes(utf8.encode(mat.certPem));
    ctx.usePrivateKeyBytes(utf8.encode(mat.keyPem));
    return (context: ctx, material: mat);
  }

  /// Computes lowercase SHA-256 hex digest of an X.509 PEM certificate's DER bytes.
  static String computeFingerprintFromPem(String certPem) {
    final Uint8List? der = _decodePemBlock(certPem, 'CERTIFICATE');
    if (der == null || der.isEmpty) return '';
    return crypto_pkg.sha256.convert(der).toString();
  }

  /// Reads fingerprint of `tls_cert.pem` inside [certDir], or empty string if absent/invalid.
  static String readLocalCertFingerprint(Directory certDir) {
    final File f = File(p.join(certDir.path, 'tls_cert.pem'));
    if (!f.existsSync()) return '';
    try {
      return computeFingerprintFromPem(f.readAsStringSync());
    } catch (_) {
      return '';
    }
  }

  /// Returns diagnostic certificate metadata matching `agent/tls_manager.py`.
  static Map<String, dynamic> getCertificateInfo(String certPath) {
    try {
      final File f = File(certPath);
      if (!f.existsSync()) {
        return <String, dynamic>{
          'valid': false,
          'fingerprint': '',
          'days_remaining': 0,
          'san_ips': <String>[],
        };
      }
      final _ParsedCertInfo? info = _inspectCertPem(f.readAsStringSync());
      if (info == null) {
        return <String, dynamic>{
          'valid': false,
          'fingerprint': '',
          'days_remaining': 0,
          'san_ips': <String>[],
        };
      }
      final int secs =
          info.notAfter.difference(DateTime.now().toUtc()).inSeconds;
      return <String, dynamic>{
        'valid': true,
        'fingerprint': info.fingerprintHex,
        'not_before': info.notBefore.toIso8601String(),
        'not_after': info.notAfter.toIso8601String(),
        'days_remaining': secs <= 0 ? 0 : secs ~/ 86400,
        'san_ips': info.sanIps,
      };
    } catch (_) {
      return <String, dynamic>{
        'valid': false,
        'fingerprint': '',
        'days_remaining': 0,
        'san_ips': <String>[],
      };
    }
  }

  /// Detects active local non-link-local IPv4/IPv6 addresses for SAN binding.
  static Future<Set<String>> detectLocalSanIps() async {
    final Set<String> ips = <String>{'127.0.0.1', '::1'};
    try {
      final List<NetworkInterface> ifaces = await NetworkInterface.list(
        includeLoopback: true,
        includeLinkLocal: false,
      );
      for (final NetworkInterface iface in ifaces) {
        for (final InternetAddress addr in iface.addresses) {
          final String clean = addr.address.split('%').first.trim();
          if (clean.isEmpty || clean == '0.0.0.0' || clean == '::') continue;
          if (clean.startsWith('169.254.') ||
              clean.toLowerCase().startsWith('fe80:')) {
            continue;
          }
          ips.add(clean);
        }
      }
    } catch (_) {
      // Keep loopback fallback
    }
    return ips;
  }

  /// Generates a fresh self-signed ECDSA P-256 X.509 v3 certificate & PKCS#8 key in pure Dart.
  static ({
    String certPem,
    String keyPem,
    String fingerprintHex,
    DateTime notBefore,
    DateTime notAfter,
    List<String> sanIps,
  }) generateSelfSignedEcdsaP256({
    required String hostname,
    required List<String> sanIps,
    Duration validity = const Duration(days: 365),
    Random? random,
  }) {
    final Random rng = random ?? Random.secure();
    final ({BigInt d, _EcPoint q}) kp = _P256.generateKeyPair(rng);

    final Uint8List privBytes = _bigIntToFixedBytes(kp.d, 32);
    final Uint8List pubUncompressed = _encodeUncompressedPoint(kp.q);

    final DateTime now = DateTime.now().toUtc();
    final DateTime notBefore = now.subtract(const Duration(minutes: 5));
    final DateTime notAfter = now.add(validity);

    final String cleanCn =
        hostname.length > 64 ? hostname.substring(0, 64) : hostname;

    // Subject & Issuer Name: O=AI NetController, CN=<hostname>
    final Uint8List nameDer = _Der.sequence(<Uint8List>[
      _Der.set(<Uint8List>[
        _Der.sequence(<Uint8List>[
          _Der.oid(<int>[2, 5, 4, 10]),
          _Der.utf8String('AI NetController'),
        ]),
      ]),
      _Der.set(<Uint8List>[
        _Der.sequence(<Uint8List>[
          _Der.oid(<int>[2, 5, 4, 3]),
          _Der.utf8String(cleanCn),
        ]),
      ]),
    ]);

    // SubjectPublicKeyInfo: ECDSA prime256v1
    final Uint8List ecAlgId = _Der.sequence(<Uint8List>[
      _Der.oid(<int>[1, 2, 840, 10045, 2, 1]), // id-ecPublicKey
      _Der.oid(<int>[1, 2, 840, 10045, 3, 1, 7]), // prime256v1
    ]);
    final Uint8List spki = _Der.sequence(<Uint8List>[
      ecAlgId,
      _Der.bitString(pubUncompressed),
    ]);

    // Signature AlgorithmIdentifier: ecdsa-with-SHA256 (parameters omitted per RFC 5758)
    final Uint8List sigAlgId = _Der.sequence(<Uint8List>[
      _Der.oid(<int>[1, 2, 840, 10045, 4, 3, 2]),
    ]);

    // SAN extension entries
    final List<Uint8List> sanEntries = <Uint8List>[
      _Der.contextPrimitive(2, Uint8List.fromList(ascii.encode('localhost'))),
    ];
    if (cleanCn.toLowerCase() != 'localhost' && _isSafeDnsName(cleanCn)) {
      sanEntries.add(
        _Der.contextPrimitive(2, Uint8List.fromList(ascii.encode(cleanCn))),
      );
    }
    final List<String> validSanIps = <String>[];
    for (final String ipStr in sanIps) {
      final InternetAddress? parsed = InternetAddress.tryParse(ipStr);
      if (parsed != null) {
        validSanIps.add(parsed.address);
        sanEntries.add(_Der.contextPrimitive(7, parsed.rawAddress));
      }
    }

    final Uint8List sanExt = _Der.sequence(<Uint8List>[
      _Der.oid(<int>[2, 5, 29, 17]), // subjectAltName
      _Der.octetString(_Der.sequence(sanEntries)),
    ]);

    final Uint8List basicConstraintsExt = _Der.sequence(<Uint8List>[
      _Der.oid(<int>[2, 5, 29, 19]), // basicConstraints
      _Der.boolean(true), // critical
      _Der.octetString(_Der.sequence(const <Uint8List>[])), // CA=false
    ]);

    // KeyUsage: digitalSignature (bit 0 -> 0x80 with 7 unused bits)
    final Uint8List keyUsageExt = _Der.sequence(<Uint8List>[
      _Der.oid(<int>[2, 5, 29, 15]),
      _Der.boolean(true), // critical
      _Der.octetString(_Der.bitString(Uint8List.fromList(<int>[0x80]), unusedBits: 7)),
    ]);

    // ExtendedKeyUsage: id-kp-serverAuth
    final Uint8List extKeyUsageExt = _Der.sequence(<Uint8List>[
      _Der.oid(<int>[2, 5, 29, 37]),
      _Der.octetString(_Der.sequence(<Uint8List>[
        _Der.oid(<int>[1, 3, 6, 1, 5, 5, 7, 3, 1]),
      ])),
    ]);

    final Uint8List extensions = _Der.contextConstructed(
      3,
      _Der.sequence(<Uint8List>[
        sanExt,
        basicConstraintsExt,
        keyUsageExt,
        extKeyUsageExt,
      ]),
    );

    // Random positive 16-byte serial number
    final Uint8List serialBytes = Uint8List(16);
    for (int i = 0; i < serialBytes.length; i++) {
      serialBytes[i] = rng.nextInt(256);
    }
    serialBytes[0] = (serialBytes[0] & 0x7F) | 0x01; // positive & non-zero MSB

    final Uint8List tbsCert = _Der.sequence(<Uint8List>[
      _Der.contextConstructed(0, _Der.integerFromInt(2)), // version v3
      _Der.integerFromUnsignedBytes(serialBytes),
      sigAlgId,
      nameDer,
      _Der.sequence(<Uint8List>[
        _Der.x509Time(notBefore),
        _Der.x509Time(notAfter),
      ]),
      nameDer,
      spki,
      extensions,
    ]);

    // Sign TBSCertificate with ECDSA P-256 + SHA-256
    final Uint8List tbsDigest =
        Uint8List.fromList(crypto_pkg.sha256.convert(tbsCert).bytes);
    final ({BigInt r, BigInt s}) sig = _P256.signDigest(kp.d, tbsDigest, rng);
    final Uint8List sigDer = _Der.sequence(<Uint8List>[
      _Der.integerFromBigInt(sig.r),
      _Der.integerFromBigInt(sig.s),
    ]);

    final Uint8List certDer = _Der.sequence(<Uint8List>[
      tbsCert,
      sigAlgId,
      _Der.bitString(sigDer),
    ]);

    // PKCS#8 PrivateKeyInfo wrapping RFC 5915 ECPrivateKey
    final Uint8List ecPrivKeyDer = _Der.sequence(<Uint8List>[
      _Der.integerFromInt(1),
      _Der.octetString(privBytes),
      _Der.contextConstructed(1, _Der.bitString(pubUncompressed)),
    ]);
    final Uint8List pkcs8Der = _Der.sequence(<Uint8List>[
      _Der.integerFromInt(0),
      ecAlgId,
      _Der.octetString(ecPrivKeyDer),
    ]);

    final String certPem = _encodePem('CERTIFICATE', certDer);
    final String keyPem = _encodePem('PRIVATE KEY', pkcs8Der);
    final String fpHex = crypto_pkg.sha256.convert(certDer).toString();

    return (
      certPem: certPem,
      keyPem: keyPem,
      fingerprintHex: fpHex,
      notBefore: notBefore,
      notAfter: notAfter,
      sanIps: validSanIps..sort(),
    );
  }

  static bool _isSafeDnsName(String s) {
    if (s.isEmpty || s.length > 253) return false;
    return RegExp(r'^[A-Za-z0-9][A-Za-z0-9.-]*$').hasMatch(s);
  }

  static void _atomicWriteString(String destPath, String content) {
    final File dest = File(destPath);
    if (!dest.parent.existsSync()) {
      dest.parent.createSync(recursive: true);
    }
    final int randId = Random.secure().nextInt(0x7FFFFFFF);
    final File tmp = File('$destPath.tmp.$pid.$randId');
    try {
      tmp.writeAsStringSync(content, flush: true);
      tmp.renameSync(destPath);
    } catch (_) {
      try {
        if (tmp.existsSync()) tmp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  static _ParsedCertInfo? _validateExistingPair({
    required String certPem,
    required String keyPem,
    required Set<String> requiredIps,
  }) {
    final _ParsedCertInfo? info = _inspectCertPem(certPem);
    if (info == null) return null;

    // Verify private key public point matches certificate's public key bytes
    final Uint8List? keyDer = _decodePemBlock(keyPem, 'PRIVATE KEY') ??
        _decodePemBlock(keyPem, 'EC PRIVATE KEY');
    if (keyDer == null) return null;
    if (info.publicKeyBytes == null || !_keyMatchesCertPubKey(keyDer, info.publicKeyBytes!)) {
      return null;
    }

    final DateTime now = DateTime.now().toUtc();
    if (info.notBefore.isAfter(now.add(const Duration(minutes: 5)))) {
      return null;
    }
    if (info.notAfter.difference(now) <= const Duration(days: 14)) {
      return null;
    }

    final Set<String> certIps = info.sanIps.toSet();
    for (final String reqIp in requiredIps) {
      final InternetAddress? parsed = InternetAddress.tryParse(reqIp);
      if (parsed != null && !certIps.contains(parsed.address)) {
        return null;
      }
    }
    return info;
  }

  static bool _keyMatchesCertPubKey(Uint8List keyDer, Uint8List certPubUncompressed) {
    try {
      final _DerNode root = _DerReader.parse(keyDer);
      if (root.tag != 0x30 || root.children.length < 2) return false;
      Uint8List? ecPrivBytes;
      // PKCS#8: [INTEGER 0, AlgorithmIdentifier, OCTET STRING(ECPrivateKey)]
      if (root.children.length >= 3 &&
          root.children[0].tag == 0x02 &&
          root.children[2].tag == 0x04) {
        final _DerNode inner = _DerReader.parse(root.children[2].content);
        if (inner.tag == 0x30 &&
            inner.children.length >= 2 &&
            inner.children[1].tag == 0x04) {
          ecPrivBytes = inner.children[1].content;
        }
      } else if (root.children[0].tag == 0x02 && root.children[1].tag == 0x04) {
        // SEC1 EC PRIVATE KEY
        ecPrivBytes = root.children[1].content;
      }
      if (ecPrivBytes == null || ecPrivBytes.isEmpty || ecPrivBytes.length > 32) {
        return false;
      }
      final BigInt d = _bytesToBigInt(ecPrivBytes);
      if (d <= BigInt.zero || d >= _P256.n) return false;
      final _EcPoint q = _P256.scalarMultBase(d);
      final Uint8List derived = _encodeUncompressedPoint(q);
      if (derived.length != certPubUncompressed.length) return false;
      for (int i = 0; i < derived.length; i++) {
        if (derived[i] != certPubUncompressed[i]) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static _ParsedCertInfo? _inspectCertPem(String certPem) {
    final Uint8List? der = _decodePemBlock(certPem, 'CERTIFICATE');
    if (der == null || der.isEmpty) return null;
    try {
      final _DerNode cert = _DerReader.parse(der);
      if (cert.tag != 0x30 || cert.children.isEmpty) return null;
      final _DerNode tbs = cert.children[0];
      if (tbs.tag != 0x30 || tbs.children.length < 6) return null;

      int idx = 0;
      if (tbs.children[0].tag == 0xA0) idx++; // optional [0] version
      idx += 3; // serialNumber, signatureAlg, issuer
      if (idx + 2 >= tbs.children.length) return null;

      final _DerNode validity = tbs.children[idx++];
      if (validity.tag != 0x30 || validity.children.length < 2) return null;
      final DateTime? notBefore = _parseX509Time(validity.children[0]);
      final DateTime? notAfter = _parseX509Time(validity.children[1]);
      if (notBefore == null || notAfter == null) return null;

      idx++; // subject
      final _DerNode spki = tbs.children[idx++];
      Uint8List? pubBytes;
      if (spki.tag == 0x30 &&
          spki.children.length >= 2 &&
          spki.children[1].tag == 0x03 &&
          spki.children[1].content.length > 1) {
        pubBytes = Uint8List.sublistView(spki.children[1].content, 1);
      }

      final List<String> sanIps = <String>[];
      for (int i = idx; i < tbs.children.length; i++) {
        final _DerNode extWrapper = tbs.children[i];
        if (extWrapper.tag == 0xA3 && extWrapper.children.isNotEmpty) {
          final _DerNode extSeq = extWrapper.children[0];
          for (final _DerNode ext in extSeq.children) {
            if (ext.tag != 0x30 || ext.children.length < 2) continue;
            final _DerNode oidNode = ext.children[0];
            // 2.5.29.17 => bytes [0x55, 0x1D, 0x11]
            if (oidNode.tag == 0x06 &&
                oidNode.content.length == 3 &&
                oidNode.content[0] == 0x55 &&
                oidNode.content[1] == 0x1D &&
                oidNode.content[2] == 0x11) {
              final _DerNode valOctet = ext.children.last;
              if (valOctet.tag == 0x04) {
                final _DerNode sanSeq = _DerReader.parse(valOctet.content);
                for (final _DerNode entry in sanSeq.children) {
                  if (entry.tag == 0x87 &&
                      (entry.content.length == 4 || entry.content.length == 16)) {
                    sanIps.add(
                      InternetAddress.fromRawAddress(entry.content).address,
                    );
                  }
                }
              }
            }
          }
        }
      }
      sanIps.sort();
      return _ParsedCertInfo(
        fingerprintHex: crypto_pkg.sha256.convert(der).toString(),
        notBefore: notBefore,
        notAfter: notAfter,
        sanIps: sanIps,
        publicKeyBytes: pubBytes,
      );
    } catch (_) {
      return null;
    }
  }
}

class _ParsedCertInfo {
  const _ParsedCertInfo({
    required this.fingerprintHex,
    required this.notBefore,
    required this.notAfter,
    required this.sanIps,
    required this.publicKeyBytes,
  });

  final String fingerprintHex;
  final DateTime notBefore;
  final DateTime notAfter;
  final List<String> sanIps;
  final Uint8List? publicKeyBytes;
}

// =============================================================================
// Pure-Dart NIST P-256 (secp256r1) Elliptic Curve + ECDSA-SHA256
// =============================================================================

class _EcPoint {
  const _EcPoint(this.x, this.y) : isInfinity = false;
  const _EcPoint.infinity()
      : x = null,
        y = null,
        isInfinity = true;

  final BigInt? x;
  final BigInt? y;
  final bool isInfinity;
}

class _JacPoint {
  const _JacPoint(this.x, this.y, this.z);
  final BigInt x;
  final BigInt y;
  final BigInt z;
  bool get isInfinity => z == BigInt.zero;
}

abstract final class _P256 {
  static final BigInt p = BigInt.parse(
    'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
    radix: 16,
  );
  static final BigInt n = BigInt.parse(
    'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
    radix: 16,
  );
  static final BigInt gx = BigInt.parse(
    '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296',
    radix: 16,
  );
  static final BigInt gy = BigInt.parse(
    '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
    radix: 16,
  );
  static final BigInt _two = BigInt.from(2);
  static final BigInt _three = BigInt.from(3);
  static final BigInt _four = BigInt.from(4);
  static final BigInt _eight = BigInt.from(8);
  static final BigInt _halfN = n >> 1;

  static BigInt _modP(BigInt v) {
    final BigInt r = v % p;
    return r.isNegative ? r + p : r;
  }

  static _JacPoint _double(_JacPoint pt) {
    if (pt.isInfinity || pt.y == BigInt.zero) {
      return _JacPoint(BigInt.one, BigInt.one, BigInt.zero);
    }
    final BigInt x1 = pt.x;
    final BigInt y1 = pt.y;
    final BigInt z1 = pt.z;

    final BigInt z1Sq = _modP(z1 * z1);
    final BigInt y1Sq = _modP(y1 * y1);
    final BigInt s = _modP(_four * x1 * y1Sq);
    // For P-256, a = -3, so M = 3*(X1 - Z1^2)*(X1 + Z1^2)
    final BigInt m = _modP(_three * _modP(x1 - z1Sq) * _modP(x1 + z1Sq));
    final BigInt x3 = _modP(m * m - _two * s);
    final BigInt y3 = _modP(m * (s - x3) - _eight * y1Sq * y1Sq);
    final BigInt z3 = _modP(_two * y1 * z1);
    return _JacPoint(x3, y3, z3);
  }

  static _JacPoint _add(_JacPoint p1, _JacPoint p2) {
    if (p1.isInfinity) return p2;
    if (p2.isInfinity) return p1;

    final BigInt z1Sq = _modP(p1.z * p1.z);
    final BigInt z2Sq = _modP(p2.z * p2.z);
    final BigInt u1 = _modP(p1.x * z2Sq);
    final BigInt u2 = _modP(p2.x * z1Sq);
    final BigInt s1 = _modP(p1.y * p2.z * z2Sq);
    final BigInt s2 = _modP(p2.y * p1.z * z1Sq);

    if (u1 == u2) {
      if (s1 != s2) {
        return _JacPoint(BigInt.one, BigInt.one, BigInt.zero);
      }
      return _double(p1);
    }

    final BigInt h = _modP(u2 - u1);
    final BigInt r = _modP(s2 - s1);
    final BigInt h2 = _modP(h * h);
    final BigInt h3 = _modP(h2 * h);
    final BigInt u1h2 = _modP(u1 * h2);

    final BigInt x3 = _modP(r * r - h3 - _two * u1h2);
    final BigInt y3 = _modP(r * (u1h2 - x3) - s1 * h3);
    final BigInt z3 = _modP(h * p1.z * p2.z);
    return _JacPoint(x3, y3, z3);
  }

  static _EcPoint scalarMultBase(BigInt k) {
    final BigInt scalar = k % n;
    if (scalar == BigInt.zero) return const _EcPoint.infinity();

    _JacPoint acc = _JacPoint(BigInt.one, BigInt.one, BigInt.zero);
    _JacPoint addend = _JacPoint(gx, gy, BigInt.one);

    BigInt cur = scalar;
    while (cur > BigInt.zero) {
      if (cur.isOdd) {
        acc = _add(acc, addend);
      }
      addend = _double(addend);
      cur >>= 1;
    }

    if (acc.isInfinity) return const _EcPoint.infinity();
    final BigInt zInv = acc.z.modInverse(p);
    final BigInt zInv2 = _modP(zInv * zInv);
    final BigInt zInv3 = _modP(zInv2 * zInv);
    return _EcPoint(_modP(acc.x * zInv2), _modP(acc.y * zInv3));
  }

  static BigInt _randomScalar(Random rng) {
    final Uint8List buf = Uint8List(32);
    while (true) {
      for (int i = 0; i < 32; i++) {
        buf[i] = rng.nextInt(256);
      }
      final BigInt v = _bytesToBigInt(buf);
      if (v >= BigInt.one && v < n) return v;
    }
  }

  static ({BigInt d, _EcPoint q}) generateKeyPair(Random rng) {
    final BigInt d = _randomScalar(rng);
    return (d: d, q: scalarMultBase(d));
  }

  static ({BigInt r, BigInt s}) signDigest(
    BigInt privateKeyD,
    Uint8List sha256Digest,
    Random rng,
  ) {
    final BigInt z = _bytesToBigInt(sha256Digest) % n;
    while (true) {
      final BigInt k = _randomScalar(rng);
      final _EcPoint rPt = scalarMultBase(k);
      if (rPt.isInfinity || rPt.x == null) continue;
      final BigInt r = rPt.x! % n;
      if (r == BigInt.zero) continue;
      final BigInt kInv = k.modInverse(n);
      BigInt s = (kInv * ((z + r * privateKeyD) % n)) % n;
      if (s == BigInt.zero) continue;
      // Canonical low-S normalization
      if (s > _halfN) {
        s = n - s;
      }
      return (r: r, s: s);
    }
  }
}

Uint8List _encodeUncompressedPoint(_EcPoint pt) {
  final Uint8List out = Uint8List(65);
  out[0] = 0x04;
  out.setRange(1, 33, _bigIntToFixedBytes(pt.x!, 32));
  out.setRange(33, 65, _bigIntToFixedBytes(pt.y!, 32));
  return out;
}

Uint8List _bigIntToFixedBytes(BigInt value, int length) {
  final Uint8List out = Uint8List(length);
  BigInt cur = value;
  for (int i = length - 1; i >= 0; i--) {
    out[i] = (cur & BigInt.from(0xFF)).toInt();
    cur >>= 8;
  }
  return out;
}

BigInt _bytesToBigInt(Uint8List bytes) {
  BigInt result = BigInt.zero;
  for (int i = 0; i < bytes.length; i++) {
    result = (result << 8) | BigInt.from(bytes[i]);
  }
  return result;
}

String _encodePem(String label, Uint8List der) {
  final String b64 = base64Encode(der);
  final StringBuffer sb = StringBuffer('-----BEGIN $label-----\n');
  for (int i = 0; i < b64.length; i += 64) {
    final int end = (i + 64 < b64.length) ? i + 64 : b64.length;
    sb.writeln(b64.substring(i, end));
  }
  sb.writeln('-----END $label-----');
  return sb.toString();
}

Uint8List? _decodePemBlock(String pem, String label) {
  final String begin = '-----BEGIN $label-----';
  final String end = '-----END $label-----';
  final int startIdx = pem.indexOf(begin);
  if (startIdx < 0) return null;
  final int endIdx = pem.indexOf(end, startIdx + begin.length);
  if (endIdx < 0) return null;
  final String body = pem
      .substring(startIdx + begin.length, endIdx)
      .replaceAll(RegExp(r'\s+'), '');
  try {
    return Uint8List.fromList(base64Decode(body));
  } catch (_) {
    return null;
  }
}

// =============================================================================
// Minimal ASN.1 DER Encoder & Reader
// =============================================================================

abstract final class _Der {
  static Uint8List _tlv(int tag, Uint8List content) {
    final List<int> lenBytes = _encodeLength(content.length);
    final Uint8List out = Uint8List(1 + lenBytes.length + content.length);
    out[0] = tag;
    out.setRange(1, 1 + lenBytes.length, lenBytes);
    out.setRange(1 + lenBytes.length, out.length, content);
    return out;
  }

  static List<int> _encodeLength(int len) {
    if (len < 128) return <int>[len];
    final List<int> bytes = <int>[];
    int n = len;
    while (n > 0) {
      bytes.insert(0, n & 0xFF);
      n >>= 8;
    }
    return <int>[0x80 | bytes.length, ...bytes];
  }

  static Uint8List _concat(List<Uint8List> items) {
    int total = 0;
    for (final Uint8List i in items) {
      total += i.length;
    }
    final Uint8List out = Uint8List(total);
    int offset = 0;
    for (final Uint8List i in items) {
      out.setRange(offset, offset + i.length, i);
      offset += i.length;
    }
    return out;
  }

  static Uint8List sequence(List<Uint8List> items) => _tlv(0x30, _concat(items));

  static Uint8List set(List<Uint8List> items) => _tlv(0x31, _concat(items));

  static Uint8List boolean(bool val) =>
      _tlv(0x01, Uint8List.fromList(<int>[val ? 0xFF : 0x00]));

  static Uint8List octetString(Uint8List bytes) => _tlv(0x04, bytes);

  static Uint8List utf8String(String s) =>
      _tlv(0x0C, Uint8List.fromList(utf8.encode(s)));

  static Uint8List bitString(Uint8List bytes, {int unusedBits = 0}) {
    final Uint8List content = Uint8List(1 + bytes.length);
    content[0] = unusedBits;
    content.setRange(1, content.length, bytes);
    return _tlv(0x03, content);
  }

  static Uint8List contextConstructed(int tagNum, Uint8List content) =>
      _tlv(0xA0 | tagNum, content);

  static Uint8List contextPrimitive(int tagNum, Uint8List content) =>
      _tlv(0x80 | tagNum, content);

  static Uint8List integerFromInt(int value) =>
      integerFromBigInt(BigInt.from(value));

  static Uint8List integerFromBigInt(BigInt value) {
    if (value == BigInt.zero) return _tlv(0x02, Uint8List.fromList(<int>[0]));
    final List<int> bytes = <int>[];
    BigInt cur = value;
    while (cur > BigInt.zero) {
      bytes.insert(0, (cur & BigInt.from(0xFF)).toInt());
      cur >>= 8;
    }
    if ((bytes[0] & 0x80) != 0) {
      bytes.insert(0, 0x00);
    }
    return _tlv(0x02, Uint8List.fromList(bytes));
  }

  static Uint8List integerFromUnsignedBytes(Uint8List raw) {
    int start = 0;
    while (start < raw.length - 1 && raw[start] == 0) {
      start++;
    }
    final Uint8List trimmed = Uint8List.sublistView(raw, start);
    if ((trimmed[0] & 0x80) != 0) {
      final Uint8List padded = Uint8List(trimmed.length + 1);
      padded[0] = 0x00;
      padded.setRange(1, padded.length, trimmed);
      return _tlv(0x02, padded);
    }
    return _tlv(0x02, trimmed);
  }

  static Uint8List oid(List<int> arcs) {
    final List<int> out = <int>[arcs[0] * 40 + arcs[1]];
    for (int i = 2; i < arcs.length; i++) {
      int v = arcs[i];
      if (v < 128) {
        out.add(v);
      } else {
        final List<int> enc = <int>[v & 0x7F];
        v >>= 7;
        while (v > 0) {
          enc.insert(0, 0x80 | (v & 0x7F));
          v >>= 7;
        }
        out.addAll(enc);
      }
    }
    return _tlv(0x06, Uint8List.fromList(out));
  }

  static Uint8List x509Time(DateTime utc) {
    final DateTime t = utc.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    if (t.year >= 1950 && t.year <= 2049) {
      final String s =
          '${two(t.year % 100)}${two(t.month)}${two(t.day)}${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
      return _tlv(0x17, Uint8List.fromList(ascii.encode(s)));
    }
    final String s =
        '${t.year.toString().padLeft(4, '0')}${two(t.month)}${two(t.day)}${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
    return _tlv(0x18, Uint8List.fromList(ascii.encode(s)));
  }
}

class _DerNode {
  const _DerNode(this.tag, this.content, this.children);
  final int tag;
  final Uint8List content;
  final List<_DerNode> children;
}

abstract final class _DerReader {
  static _DerNode parse(Uint8List data) => _readAt(data, 0).node;

  static ({_DerNode node, int nextOffset}) _readAt(Uint8List data, int offset) {
    if (offset + 2 > data.length) {
      throw const FormatException('Truncated DER TLV');
    }
    final int tag = data[offset++];
    int len = data[offset++];
    if ((len & 0x80) != 0) {
      final int numBytes = len & 0x7F;
      if (numBytes == 0 || numBytes > 4 || offset + numBytes > data.length) {
        throw const FormatException('Invalid DER length');
      }
      len = 0;
      for (int i = 0; i < numBytes; i++) {
        len = (len << 8) | data[offset++];
      }
    }
    if (offset + len > data.length) {
      throw const FormatException('DER content exceeds buffer');
    }
    final Uint8List content = Uint8List.sublistView(data, offset, offset + len);
    final List<_DerNode> children = <_DerNode>[];
    final bool isConstructed = (tag & 0x20) != 0;
    if (isConstructed) {
      int pos = 0;
      while (pos < content.length) {
        final ({_DerNode node, int nextOffset}) child = _readAt(content, pos);
        children.add(child.node);
        pos = child.nextOffset;
      }
    }
    return (node: _DerNode(tag, content, children), nextOffset: offset + len);
  }
}

DateTime? _parseX509Time(_DerNode node) {
  if (node.tag != 0x17 && node.tag != 0x18) return null;
  final String s = ascii.decode(node.content, allowInvalid: true);
  if (!s.endsWith('Z')) return null;
  try {
    if (node.tag == 0x17 && s.length == 13) {
      final int yy = int.parse(s.substring(0, 2));
      final int year = yy >= 50 ? 1900 + yy : 2000 + yy;
      return DateTime.utc(
        year,
        int.parse(s.substring(2, 4)),
        int.parse(s.substring(4, 6)),
        int.parse(s.substring(6, 8)),
        int.parse(s.substring(8, 10)),
        int.parse(s.substring(10, 12)),
      );
    }
    if (node.tag == 0x18 && s.length == 15) {
      return DateTime.utc(
        int.parse(s.substring(0, 4)),
        int.parse(s.substring(4, 6)),
        int.parse(s.substring(6, 8)),
        int.parse(s.substring(8, 10)),
        int.parse(s.substring(10, 12)),
        int.parse(s.substring(12, 14)),
      );
    }
  } catch (_) {}
  return null;
}
