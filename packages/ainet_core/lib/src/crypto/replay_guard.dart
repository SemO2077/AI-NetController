import 'dart:typed_data';

/// Default RFC 6479 sliding replay window width (64-bit).
const int kDefaultReplayWindowSize = 64;

/// Parsed 12-byte ChaCha20-Poly1305 wire nonce (`[4B epoch][8B seq]`).
typedef NonceEpochSeq = ({int epoch, int seq});

/// Extracts and validates the big-endian `(epoch, seq)` pair from a 12-byte nonce.
///
/// Returns `null` if [nonce] is shorter than 12 bytes or `epoch != expectedEpoch`.
NonceEpochSeq? parseAndValidateNonceEpoch(
  Uint8List nonce, {
  int expectedEpoch = 0,
}) {
  if (nonce.length < 12) return null;
  final int epoch =
      (nonce[0] << 24) | (nonce[1] << 16) | (nonce[2] << 8) | nonce[3];
  if (epoch != expectedEpoch) return null;
  final int seq = (nonce[4] << 56) |
      (nonce[5] << 48) |
      (nonce[6] << 40) |
      (nonce[7] << 32) |
      (nonce[8] << 24) |
      (nonce[9] << 16) |
      (nonce[10] << 8) |
      nonce[11];
  return (epoch: epoch, seq: seq);
}

/// RFC 6479 Sliding-Window Anti-Replay Engine.
///
/// Uses a zero-allocation `Uint32List` bitset for windows up to 1024 bits
/// (default 64 bits = two 32-bit words) and falls back to `BigInt` for wider
/// windows.
class SlidingWindowReplayGuard {
  final int windowSize;
  int _maxSeq = 0;
  late final Uint32List _words;
  late final int _topWordIndex;
  late final int _topWordMask;
  BigInt _bitmap = BigInt.zero;
  late final BigInt _bigWindowMask;
  bool _initialized = false;

  int get maxSeq => _maxSeq;
  bool get isInitialized => _initialized;

  SlidingWindowReplayGuard({this.windowSize = kDefaultReplayWindowSize}) {
    if (windowSize <= 0) {
      throw ArgumentError.value(windowSize, 'windowSize', 'must be > 0');
    }
    if (windowSize <= 1024) {
      final int wordCount = (windowSize + 31) >> 5;
      _words = Uint32List(wordCount);
      _topWordIndex = wordCount - 1;
      final int rem = windowSize & 31;
      _topWordMask = rem == 0 ? 0xFFFFFFFF : ((1 << rem) - 1);
      _bigWindowMask = BigInt.zero;
    } else {
      _words = Uint32List(0);
      _topWordIndex = 0;
      _topWordMask = 0xFFFFFFFF;
      _bigWindowMask = (BigInt.one << windowSize) - BigInt.one;
    }
  }

  /// Non-mutating check to prevent replay state pollution prior to AEAD MAC verification.
  bool canAccept(int seq) {
    if (seq <= 0) return false;
    if (!_initialized) return true;
    final int diff = seq - _maxSeq;
    if (diff > 0) return true;
    final int absDiff = -diff;
    if (absDiff >= windowSize) return false;
    if (windowSize <= 1024) {
      return (_words[absDiff >> 5] & (1 << (absDiff & 31))) == 0;
    }
    final BigInt bitMask = BigInt.one << absDiff;
    return (_bitmap & bitMask) == BigInt.zero;
  }

  /// Validates [seq] and updates the sliding window if fresh.
  bool validateAndUpdate(int seq) {
    if (seq <= 0) return false;
    if (!_initialized) {
      _maxSeq = seq;
      if (windowSize <= 1024) {
        _words[0] = 1;
        for (int i = 1; i < _words.length; i++) {
          _words[i] = 0;
        }
      } else {
        _bitmap = BigInt.one;
      }
      _initialized = true;
      return true;
    }

    final int diff = seq - _maxSeq;
    if (windowSize <= 1024) {
      if (diff > 0) {
        if (diff >= windowSize) {
          _words[0] = 1;
          for (int i = 1; i < _words.length; i++) {
            _words[i] = 0;
          }
        } else {
          final int wordShift = diff >> 5;
          final int bitShift = diff & 31;
          for (int i = _topWordIndex; i >= 0; i--) {
            final int src = i - wordShift;
            int v = src >= 0 ? _words[src] : 0;
            if (bitShift != 0) {
              v = (v << bitShift) & 0xFFFFFFFF;
              if (src - 1 >= 0) {
                v |= _words[src - 1] >>> (32 - bitShift);
              }
            }
            _words[i] = v;
          }
          _words[0] |= 1;
          _words[_topWordIndex] &= _topWordMask;
        }
        _maxSeq = seq;
        return true;
      } else {
        final int absDiff = -diff;
        if (absDiff >= windowSize) return false;
        final int wordIdx = absDiff >> 5;
        final int bitMask = 1 << (absDiff & 31);
        if ((_words[wordIdx] & bitMask) != 0) return false;
        _words[wordIdx] |= bitMask;
        return true;
      }
    }

    if (diff > 0) {
      if (diff < windowSize) {
        _bitmap = ((_bitmap << diff) | BigInt.one) & _bigWindowMask;
      } else {
        _bitmap = BigInt.one;
      }
      _maxSeq = seq;
      return true;
    } else {
      final int absDiff = -diff;
      if (absDiff >= windowSize) return false;
      final BigInt bitMask = BigInt.one << absDiff;
      if ((_bitmap & bitMask) != BigInt.zero) return false;
      _bitmap = _bitmap | bitMask;
      return true;
    }
  }

  /// Resets the replay window to its initial uninitialized state.
  void reset() {
    _maxSeq = 0;
    _initialized = false;
    for (int i = 0; i < _words.length; i++) {
      _words[i] = 0;
    }
    _bitmap = BigInt.zero;
  }
}
