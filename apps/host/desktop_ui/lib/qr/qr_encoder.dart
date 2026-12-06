import 'dart:convert';
import 'dart:typed_data';

/// Pure-Dart ISO/IEC 18004 QR Code matrix generator (Byte mode, ECC Level L,
/// versions 1..8, up to 192 UTF-8 bytes).
///
/// Ported directly from `agent/cyber_ui_theme.py` (`generate_qr_matrix`) so the
/// Flutter desktop control panel produces byte-identical scannable matrices
/// without pulling in any third-party QR dependency.
class QrMatrix {
  const QrMatrix({
    required this.version,
    required this.size,
    required this.modules,
  });

  final int version;
  final int size;

  /// Row-major boolean grid (`modules[row][col]`, `true` = dark module).
  final List<List<bool>> modules;

  bool isDark(int row, int col) => modules[row][col];
}

class _QrSpec {
  const _QrSpec(
    this.version,
    this.totalDataCodewords,
    this.ecPerBlock,
    this.g1Blocks,
    this.g1DataCw,
    this.g2Blocks,
    this.g2DataCw,
    this.alignCenters,
  );

  final int version;
  final int totalDataCodewords;
  final int ecPerBlock;
  final int g1Blocks;
  final int g1DataCw;
  final int g2Blocks;
  final int g2DataCw;
  final List<int> alignCenters;
}

const List<_QrSpec> _specsEccL = <_QrSpec>[
  _QrSpec(1, 19, 7, 1, 19, 0, 0, <int>[]),
  _QrSpec(2, 34, 10, 1, 34, 0, 0, <int>[6, 18]),
  _QrSpec(3, 55, 15, 1, 55, 0, 0, <int>[6, 22]),
  _QrSpec(4, 80, 20, 1, 80, 0, 0, <int>[6, 26]),
  _QrSpec(5, 108, 26, 1, 108, 0, 0, <int>[6, 30]),
  _QrSpec(6, 136, 18, 2, 68, 0, 0, <int>[6, 34]),
  _QrSpec(7, 156, 20, 2, 78, 0, 0, <int>[6, 22, 38]),
  _QrSpec(8, 194, 24, 2, 97, 0, 0, <int>[6, 24, 42]),
];

final Uint8List _gfExp = _buildGfExp();
final Uint8List _gfLog = _buildGfLog();
final Map<int, List<int>> _rsGenCache = <int, List<int>>{};

Uint8List _buildGfExp() {
  final exp = Uint8List(512);
  var x = 1;
  for (var i = 0; i < 255; i++) {
    exp[i] = x;
    x <<= 1;
    if ((x & 0x100) != 0) {
      x ^= 0x11D;
    }
  }
  for (var i = 255; i < 512; i++) {
    exp[i] = exp[i - 255];
  }
  return exp;
}

Uint8List _buildGfLog() {
  final log = Uint8List(256);
  var x = 1;
  for (var i = 0; i < 255; i++) {
    log[x] = i;
    x <<= 1;
    if ((x & 0x100) != 0) {
      x ^= 0x11D;
    }
  }
  return log;
}

int _gfMul(int x, int y) {
  if (x == 0 || y == 0) return 0;
  return _gfExp[_gfLog[x] + _gfLog[y]];
}

List<int> _rsGeneratorPoly(int degree) {
  final cached = _rsGenCache[degree];
  if (cached != null) return cached;
  var g = <int>[1];
  for (var i = 0; i < degree; i++) {
    final ng = List<int>.filled(g.length + 1, 0);
    final factor = _gfExp[i];
    for (var j = 0; j < g.length; j++) {
      final coef = g[j];
      ng[j] ^= coef;
      ng[j + 1] ^= _gfMul(coef, factor);
    }
    g = ng;
  }
  _rsGenCache[degree] = g;
  return g;
}

List<int> _rsRemainder(List<int> data, int ecCount) {
  final gen = _rsGeneratorPoly(ecCount);
  final res = List<int>.filled(data.length + ecCount, 0);
  for (var i = 0; i < data.length; i++) {
    res[i] = data[i];
  }
  for (var i = 0; i < data.length; i++) {
    final coef = res[i];
    if (coef != 0) {
      for (var j = 1; j < gen.length; j++) {
        res[i + j] ^= _gfMul(gen[j], coef);
      }
    }
  }
  return res.sublist(data.length);
}

void _appendBits(List<int> buf, int val, int length) {
  for (var i = length - 1; i >= 0; i--) {
    buf.add((val >> i) & 1);
  }
}

int _formatBitsEccL(int maskId) {
  // ECC Level L indicator = 0b01
  final data = (0x01 << 3) | (maskId & 0x7);
  var rem = data << 10;
  const poly = 0x537; // 0b10100110111
  for (var i = 14; i >= 10; i--) {
    if (((rem >> i) & 1) != 0) {
      rem ^= poly << (i - 10);
    }
  }
  return ((data << 10) | rem) ^ 0x5412; // 0b101010000010010
}

int _versionBits(int version) {
  var rem = version << 12;
  const poly = 0x1F25; // 0b1111100100101
  for (var i = 17; i >= 12; i--) {
    if (((rem >> i) & 1) != 0) {
      rem ^= poly << (i - 12);
    }
  }
  return (version << 12) | rem;
}

bool _maskCondition(int maskId, int r, int c) {
  switch (maskId) {
    case 0:
      return (r + c) % 2 == 0;
    case 1:
      return r % 2 == 0;
    case 2:
      return c % 3 == 0;
    case 3:
      return (r + c) % 3 == 0;
    case 4:
      return ((r ~/ 2) + (c ~/ 3)) % 2 == 0;
    case 5:
      return ((r * c) % 2) + ((r * c) % 3) == 0;
    case 6:
      return (((r * c) % 2) + ((r * c) % 3)) % 2 == 0;
    case 7:
      return (((r + c) % 2) + ((r * c) % 3)) % 2 == 0;
    default:
      return false;
  }
}

/// Generates a standard ISO/IEC 18004 QR code matrix for UTF-8 strings up to
/// 192 bytes (safely truncated if extraordinarily oversized).
QrMatrix generateQrMatrix(String text) {
  var payload = utf8.encode(text);
  _QrSpec? spec;
  for (final s in _specsEccL) {
    final capBits = s.totalDataCodewords * 8;
    if (12 + payload.length * 8 <= capBits) {
      spec = s;
      break;
    }
  }
  if (spec == null) {
    spec = _specsEccL.last;
    payload = payload.sublist(0, spec.totalDataCodewords - 2);
  }

  final ver = spec.version;
  final size = ver * 4 + 17;

  final bits = <int>[];
  _appendBits(bits, 0x04, 4); // Byte mode
  _appendBits(bits, payload.length, 8);
  for (final byte in payload) {
    _appendBits(bits, byte, 8);
  }

  final capBits = spec.totalDataCodewords * 8;
  final terminator = (capBits - bits.length).clamp(0, 4);
  for (var i = 0; i < terminator; i++) {
    bits.add(0);
  }
  while (bits.length % 8 != 0) {
    bits.add(0);
  }

  final dataCw = <int>[];
  for (var i = 0; i < bits.length; i += 8) {
    var b = 0;
    for (var k = 0; k < 8; k++) {
      b = (b << 1) | bits[i + k];
    }
    dataCw.add(b);
  }
  const padBytes = <int>[0xEC, 0x11];
  var pi = 0;
  while (dataCw.length < spec.totalDataCodewords) {
    dataCw.add(padBytes[pi & 1]);
    pi++;
  }

  // Split into RS blocks & interleave.
  final dataBlocks = <List<int>>[];
  final ecBlocks = <List<int>>[];
  var idx = 0;
  for (final group in <(int, int)>[
    (spec.g1Blocks, spec.g1DataCw),
    (spec.g2Blocks, spec.g2DataCw),
  ]) {
    for (var n = 0; n < group.$1; n++) {
      final blk = dataCw.sublist(idx, idx + group.$2);
      idx += group.$2;
      dataBlocks.add(blk);
      ecBlocks.add(_rsRemainder(blk, spec.ecPerBlock));
    }
  }

  final codewords = <int>[];
  var maxDcw = 0;
  for (final b in dataBlocks) {
    if (b.length > maxDcw) maxDcw = b.length;
  }
  for (var i = 0; i < maxDcw; i++) {
    for (final b in dataBlocks) {
      if (i < b.length) codewords.add(b[i]);
    }
  }
  for (var i = 0; i < spec.ecPerBlock; i++) {
    for (final e in ecBlocks) {
      codewords.add(e[i]);
    }
  }

  final streamBits = <int>[];
  for (final cw in codewords) {
    _appendBits(streamBits, cw, 8);
  }
  for (var i = 0; i < 7; i++) {
    streamBits.add(0); // Version 2..6 remainder padding
  }

  final modules = List<List<bool>>.generate(
    size,
    (_) => List<bool>.filled(size, false),
  );
  final isFunc = List<List<bool>>.generate(
    size,
    (_) => List<bool>.filled(size, false),
  );

  void setFunc(int r, int c, bool val) {
    modules[r][c] = val;
    isFunc[r][c] = true;
  }

  void placeFinder(int top, int left) {
    for (var dr = -1; dr <= 7; dr++) {
      for (var dc = -1; dc <= 7; dc++) {
        final r = top + dr;
        final c = left + dc;
        if (r < 0 || r >= size || c < 0 || c >= size) continue;
        if (dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6) {
          final dark = dr == 0 ||
              dr == 6 ||
              dc == 0 ||
              dc == 6 ||
              (dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4);
          setFunc(r, c, dark);
        } else {
          setFunc(r, c, false);
        }
      }
    }
  }

  placeFinder(0, 0);
  placeFinder(0, size - 7);
  placeFinder(size - 7, 0);

  // Alignment patterns
  for (final ar in spec.alignCenters) {
    for (final ac in spec.alignCenters) {
      if (isFunc[ar][ac]) continue;
      for (var dr = -2; dr <= 2; dr++) {
        for (var dc = -2; dc <= 2; dc++) {
          final dist = dr.abs() > dc.abs() ? dr.abs() : dc.abs();
          setFunc(ar + dr, ac + dc, dist != 1);
        }
      }
    }
  }

  // Timing patterns & dark module
  for (var i = 8; i < size - 8; i++) {
    if (!isFunc[6][i]) setFunc(6, i, i % 2 == 0);
    if (!isFunc[i][6]) setFunc(i, 6, i % 2 == 0);
  }
  setFunc(size - 8, 8, true);

  // Reserve format & version info regions
  for (var i = 0; i < 9; i++) {
    if (i != 6) {
      setFunc(8, i, false);
      setFunc(i, 8, false);
    }
  }
  for (var i = 0; i < 8; i++) {
    setFunc(8, size - 1 - i, false);
  }
  for (var i = 0; i < 7; i++) {
    setFunc(size - 1 - i, 8, false);
  }
  if (ver >= 7) {
    final vbits = _versionBits(ver);
    for (var i = 0; i < 18; i++) {
      final bit = ((vbits >> i) & 1) != 0;
      setFunc(i ~/ 3, size - 11 + (i % 3), bit);
      setFunc(size - 11 + (i % 3), i ~/ 3, bit);
    }
  }

  // Place data bits in zig-zag columns
  var bitIdx = 0;
  var right = size - 1;
  var upward = true;
  while (right >= 1) {
    if (right == 6) right--;
    for (var step = 0; step < size; step++) {
      final r = upward ? (size - 1 - step) : step;
      for (final dc in const <int>[0, -1]) {
        final c = right + dc;
        if (!isFunc[r][c]) {
          final b = bitIdx < streamBits.length && streamBits[bitIdx] != 0;
          modules[r][c] = b;
          bitIdx++;
        }
      }
    }
    upward = !upward;
    right -= 2;
  }

  List<List<bool>> applyMaskAndFormat(int maskId) {
    final grid = List<List<bool>>.generate(
      size,
      (r) => List<bool>.generate(size, (c) {
        var val = modules[r][c];
        if (!isFunc[r][c] && _maskCondition(maskId, r, c)) {
          val = !val;
        }
        return val;
      }),
    );
    final fbits = _formatBitsEccL(maskId);
    for (var i = 0; i < 15; i++) {
      final bit = ((fbits >> i) & 1) != 0;
      // Horizontal
      if (i < 8) {
        grid[8][size - 1 - i] = bit;
      } else if (i < 9) {
        grid[8][7] = bit;
      } else {
        grid[8][14 - i] = bit;
      }
      // Vertical
      if (i < 6) {
        grid[i][8] = bit;
      } else if (i < 8) {
        grid[i + 1][8] = bit;
      } else {
        grid[size - 15 + i][8] = bit;
      }
    }
    return grid;
  }

  int penaltyScore(List<List<bool>> grid) {
    var score = 0;
    // Rule 1: 5+ adjacent same-color modules in rows/cols
    for (var r = 0; r < size; r++) {
      var runC = 1;
      for (var c = 1; c < size; c++) {
        if (grid[r][c] == grid[r][c - 1]) {
          runC++;
          if (runC == 5) {
            score += 3;
          } else if (runC > 5) {
            score += 1;
          }
        } else {
          runC = 1;
        }
      }
    }
    for (var c = 0; c < size; c++) {
      var runR = 1;
      for (var r = 1; r < size; r++) {
        if (grid[r][c] == grid[r - 1][c]) {
          runR++;
          if (runR == 5) {
            score += 3;
          } else if (runR > 5) {
            score += 1;
          }
        } else {
          runR = 1;
        }
      }
    }
    // Rule 2: 2x2 blocks
    for (var r = 0; r < size - 1; r++) {
      for (var c = 0; c < size - 1; c++) {
        final v = grid[r][c];
        if (grid[r][c + 1] == v &&
            grid[r + 1][c] == v &&
            grid[r + 1][c + 1] == v) {
          score += 3;
        }
      }
    }
    // Rule 4: dark ratio balance
    var dark = 0;
    for (var r = 0; r < size; r++) {
      for (var c = 0; c < size; c++) {
        if (grid[r][c]) dark++;
      }
    }
    final pct = (dark * 100) ~/ (size * size);
    score += ((pct - 50).abs() ~/ 5) * 10;
    return score;
  }

  List<List<bool>>? bestGrid;
  var bestScore = 1 << 30;
  for (var mid = 0; mid < 8; mid++) {
    final candidate = applyMaskAndFormat(mid);
    final sc = penaltyScore(candidate);
    if (sc < bestScore) {
      bestScore = sc;
      bestGrid = candidate;
    }
  }

  return QrMatrix(
    version: ver,
    size: size,
    modules: bestGrid ?? applyMaskAndFormat(0),
  );
}
