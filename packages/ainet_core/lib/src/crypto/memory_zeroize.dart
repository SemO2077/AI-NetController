import 'dart:typed_data';

/// Overwrites [buffer] with zeros in-place.
///
/// Safe against unmodifiable views (no-op if [UnsupportedError] is thrown).
void zeroBytes(Uint8List buffer) {
  try {
    for (int i = 0; i < buffer.length; i++) {
      buffer[i] = 0;
    }
  } on UnsupportedError {
    // UnmodifiableUint8ListView cannot be mutated in place.
  }
}

/// Alias for [zeroBytes].
void zeroize(Uint8List buffer) => zeroBytes(buffer);

/// Overwrites an [Int64List] limb buffer with zeros in-place.
void zeroInt64Limbs(Int64List limbs) {
  for (int i = 0; i < limbs.length; i++) {
    limbs[i] = 0;
  }
}

/// Constant-time equality comparison for two byte buffers.
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  int diff = 0;
  for (int i = 0; i < a.length; i++) {
    diff |= (a[i] ^ b[i]) & 0xFF;
  }
  return diff == 0;
}
