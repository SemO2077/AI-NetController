#include "ainet_native.h"

#include <windows.h>

#include <emmintrin.h>
#include <intrin.h>

#include <algorithm>
#include <cstdint>
#include <cstring>

namespace ainet::crypto_detail {
size_t chacha20XorStreamAvx2(
    const uint32_t keyWords[8],
    const uint32_t nonceWords[3],
    uint32_t& ioCounter,
    const uint8_t* in,
    uint8_t* out,
    size_t len) noexcept;
}  // namespace ainet::crypto_detail

namespace {

bool detectAvx2() noexcept {
  int cpuInfo[4]{};
  __cpuid(cpuInfo, 0);
  if (cpuInfo[0] < 7) return false;

  __cpuid(cpuInfo, 1);
  const bool osxsave = (cpuInfo[2] & (1 << 27)) != 0;
  const bool avx = (cpuInfo[2] & (1 << 28)) != 0;
  if (!osxsave || !avx) return false;

  const unsigned long long xcr0 = _xgetbv(0);
  if ((xcr0 & 0x6ULL) != 0x6ULL) return false;

  __cpuidex(cpuInfo, 7, 0);
  return (cpuInfo[1] & (1 << 5)) != 0;
}

const bool kHasAvx2 = detectAvx2();

inline uint32_t loadLe32(const uint8_t* p) noexcept {
  uint32_t v;
  std::memcpy(&v, p, sizeof(v));
  return v;
}

inline uint64_t loadLe64(const uint8_t* p) noexcept {
  uint64_t v;
  std::memcpy(&v, p, sizeof(v));
  return v;
}

inline void storeLe32(uint8_t* p, uint32_t v) noexcept {
  std::memcpy(p, &v, sizeof(v));
}

inline void storeLe64(uint8_t* p, uint64_t v) noexcept {
  std::memcpy(p, &v, sizeof(v));
}

template <int N>
inline __m128i rotl32(__m128i x) noexcept {
  return _mm_or_si128(_mm_slli_epi32(x, N), _mm_srli_epi32(x, 32 - N));
}

template <>
inline __m128i rotl32<16>(__m128i x) noexcept {
  return _mm_shufflelo_epi16(_mm_shufflehi_epi16(x, _MM_SHUFFLE(2, 3, 0, 1)),
                             _MM_SHUFFLE(2, 3, 0, 1));
}

void chacha20BlockSse2(
    const uint32_t keyWords[8],
    uint32_t counter,
    const uint32_t nonceWords[3],
    uint8_t outBlock[64]) noexcept {
  const __m128i s0 = _mm_set_epi32(0x6b206574, 0x79622d32, 0x3320646e, 0x61707865);
  const __m128i s1 = _mm_set_epi32(
      static_cast<int>(keyWords[3]), static_cast<int>(keyWords[2]),
      static_cast<int>(keyWords[1]), static_cast<int>(keyWords[0]));
  const __m128i s2 = _mm_set_epi32(
      static_cast<int>(keyWords[7]), static_cast<int>(keyWords[6]),
      static_cast<int>(keyWords[5]), static_cast<int>(keyWords[4]));
  const __m128i s3 = _mm_set_epi32(
      static_cast<int>(nonceWords[2]), static_cast<int>(nonceWords[1]),
      static_cast<int>(nonceWords[0]), static_cast<int>(counter));

  __m128i a = s0, b = s1, c = s2, d = s3;

  auto quarterRound = [&]() noexcept {
    a = _mm_add_epi32(a, b); d = rotl32<16>(_mm_xor_si128(d, a));
    c = _mm_add_epi32(c, d); b = rotl32<12>(_mm_xor_si128(b, c));
    a = _mm_add_epi32(a, b); d = rotl32<8>(_mm_xor_si128(d, a));
    c = _mm_add_epi32(c, d); b = rotl32<7>(_mm_xor_si128(b, c));
  };

  for (int i = 0; i < 10; ++i) {
    quarterRound();
    b = _mm_shuffle_epi32(b, _MM_SHUFFLE(0, 3, 2, 1));
    c = _mm_shuffle_epi32(c, _MM_SHUFFLE(1, 0, 3, 2));
    d = _mm_shuffle_epi32(d, _MM_SHUFFLE(2, 1, 0, 3));
    quarterRound();
    b = _mm_shuffle_epi32(b, _MM_SHUFFLE(2, 1, 0, 3));
    c = _mm_shuffle_epi32(c, _MM_SHUFFLE(1, 0, 3, 2));
    d = _mm_shuffle_epi32(d, _MM_SHUFFLE(0, 3, 2, 1));
  }

  _mm_storeu_si128(reinterpret_cast<__m128i*>(outBlock + 0), _mm_add_epi32(a, s0));
  _mm_storeu_si128(reinterpret_cast<__m128i*>(outBlock + 16), _mm_add_epi32(b, s1));
  _mm_storeu_si128(reinterpret_cast<__m128i*>(outBlock + 32), _mm_add_epi32(c, s2));
  _mm_storeu_si128(reinterpret_cast<__m128i*>(outBlock + 48), _mm_add_epi32(d, s3));
}

void chacha20XorStream(
    const uint32_t keyWords[8],
    const uint32_t nonceWords[3],
    uint32_t initialCounter,
    const uint8_t* in,
    uint8_t* out,
    size_t len) noexcept {
  uint32_t ctr = initialCounter;
  size_t off = 0;

  if (kHasAvx2 && len >= 256) {
    off = ainet::crypto_detail::chacha20XorStreamAvx2(
        keyWords, nonceWords, ctr, in, out, len);
  }

  const __m128i s0 = _mm_set_epi32(0x6b206574, 0x79622d32, 0x3320646e, 0x61707865);
  const __m128i s1 = _mm_set_epi32(
      static_cast<int>(keyWords[3]), static_cast<int>(keyWords[2]),
      static_cast<int>(keyWords[1]), static_cast<int>(keyWords[0]));
  const __m128i s2 = _mm_set_epi32(
      static_cast<int>(keyWords[7]), static_cast<int>(keyWords[6]),
      static_cast<int>(keyWords[5]), static_cast<int>(keyWords[4]));

  // Register-direct 2-block (128-byte) SSE2 XOR loop (zero stack roundtrip)
  while (off + 128 <= len) {
    const __m128i s3_0 = _mm_set_epi32(
        static_cast<int>(nonceWords[2]), static_cast<int>(nonceWords[1]),
        static_cast<int>(nonceWords[0]), static_cast<int>(ctr));
    const __m128i s3_1 = _mm_set_epi32(
        static_cast<int>(nonceWords[2]), static_cast<int>(nonceWords[1]),
        static_cast<int>(nonceWords[0]), static_cast<int>(ctr + 1));
    ctr += 2;

    __m128i a0 = s0, b0 = s1, c0 = s2, d0 = s3_0;
    __m128i a1 = s0, b1 = s1, c1 = s2, d1 = s3_1;

    auto qrPair = [&]() noexcept {
      a0 = _mm_add_epi32(a0, b0); a1 = _mm_add_epi32(a1, b1);
      d0 = rotl32<16>(_mm_xor_si128(d0, a0)); d1 = rotl32<16>(_mm_xor_si128(d1, a1));
      c0 = _mm_add_epi32(c0, d0); c1 = _mm_add_epi32(c1, d1);
      b0 = rotl32<12>(_mm_xor_si128(b0, c0)); b1 = rotl32<12>(_mm_xor_si128(b1, c1));
      a0 = _mm_add_epi32(a0, b0); a1 = _mm_add_epi32(a1, b1);
      d0 = rotl32<8>(_mm_xor_si128(d0, a0)); d1 = rotl32<8>(_mm_xor_si128(d1, a1));
      c0 = _mm_add_epi32(c0, d0); c1 = _mm_add_epi32(c1, d1);
      b0 = rotl32<7>(_mm_xor_si128(b0, c0)); b1 = rotl32<7>(_mm_xor_si128(b1, c1));
    };

    for (int i = 0; i < 10; ++i) {
      qrPair();
      b0 = _mm_shuffle_epi32(b0, _MM_SHUFFLE(0, 3, 2, 1));
      c0 = _mm_shuffle_epi32(c0, _MM_SHUFFLE(1, 0, 3, 2));
      d0 = _mm_shuffle_epi32(d0, _MM_SHUFFLE(2, 1, 0, 3));
      b1 = _mm_shuffle_epi32(b1, _MM_SHUFFLE(0, 3, 2, 1));
      c1 = _mm_shuffle_epi32(c1, _MM_SHUFFLE(1, 0, 3, 2));
      d1 = _mm_shuffle_epi32(d1, _MM_SHUFFLE(2, 1, 0, 3));
      qrPair();
      b0 = _mm_shuffle_epi32(b0, _MM_SHUFFLE(2, 1, 0, 3));
      c0 = _mm_shuffle_epi32(c0, _MM_SHUFFLE(1, 0, 3, 2));
      d0 = _mm_shuffle_epi32(d0, _MM_SHUFFLE(0, 3, 2, 1));
      b1 = _mm_shuffle_epi32(b1, _MM_SHUFFLE(2, 1, 0, 3));
      c1 = _mm_shuffle_epi32(c1, _MM_SHUFFLE(1, 0, 3, 2));
      d1 = _mm_shuffle_epi32(d1, _MM_SHUFFLE(0, 3, 2, 1));
    }

    const __m128i k0 = _mm_add_epi32(a0, s0);
    const __m128i k1 = _mm_add_epi32(b0, s1);
    const __m128i k2 = _mm_add_epi32(c0, s2);
    const __m128i k3 = _mm_add_epi32(d0, s3_0);
    const __m128i k4 = _mm_add_epi32(a1, s0);
    const __m128i k5 = _mm_add_epi32(b1, s1);
    const __m128i k6 = _mm_add_epi32(c1, s2);
    const __m128i k7 = _mm_add_epi32(d1, s3_1);

    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 0),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 0)), k0));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 16),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 16)), k1));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 32),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 32)), k2));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 48),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 48)), k3));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 64),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 64)), k4));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 80),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 80)), k5));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 96),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 96)), k6));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 112),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 112)), k7));
    off += 128;
  }

  if (off + 64 <= len) {
    const __m128i s3 = _mm_set_epi32(
        static_cast<int>(nonceWords[2]), static_cast<int>(nonceWords[1]),
        static_cast<int>(nonceWords[0]), static_cast<int>(ctr++));
    __m128i a = s0, b = s1, c = s2, d = s3;
    auto qr = [&]() noexcept {
      a = _mm_add_epi32(a, b); d = rotl32<16>(_mm_xor_si128(d, a));
      c = _mm_add_epi32(c, d); b = rotl32<12>(_mm_xor_si128(b, c));
      a = _mm_add_epi32(a, b); d = rotl32<8>(_mm_xor_si128(d, a));
      c = _mm_add_epi32(c, d); b = rotl32<7>(_mm_xor_si128(b, c));
    };
    for (int i = 0; i < 10; ++i) {
      qr();
      b = _mm_shuffle_epi32(b, _MM_SHUFFLE(0, 3, 2, 1));
      c = _mm_shuffle_epi32(c, _MM_SHUFFLE(1, 0, 3, 2));
      d = _mm_shuffle_epi32(d, _MM_SHUFFLE(2, 1, 0, 3));
      qr();
      b = _mm_shuffle_epi32(b, _MM_SHUFFLE(2, 1, 0, 3));
      c = _mm_shuffle_epi32(c, _MM_SHUFFLE(1, 0, 3, 2));
      d = _mm_shuffle_epi32(d, _MM_SHUFFLE(0, 3, 2, 1));
    }
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 0),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 0)), _mm_add_epi32(a, s0)));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 16),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 16)), _mm_add_epi32(b, s1)));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 32),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 32)), _mm_add_epi32(c, s2)));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 48),
                     _mm_xor_si128(_mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 48)), _mm_add_epi32(d, s3)));
    off += 64;
  }

  if (off < len) {
    uint8_t block[64]{};
    chacha20BlockSse2(keyWords, ctr, nonceWords, block);
    for (size_t i = 0; i < len - off; ++i) {
      out[off + i] = in[off + i] ^ block[i];
    }
    ::SecureZeroMemory(block, sizeof(block));
  }
}

struct Uint128 {
  uint64_t lo = 0;
  uint64_t hi = 0;
};

inline Uint128 mul64(uint64_t a, uint64_t b) noexcept {
  Uint128 r;
  r.lo = _umul128(a, b, &r.hi);
  return r;
}

inline void add128(Uint128& acc, Uint128 v) noexcept {
  unsigned char carry = _addcarry_u64(0, acc.lo, v.lo, &acc.lo);
  _addcarry_u64(carry, acc.hi, v.hi, &acc.hi);
}

inline void addU64To128(Uint128& acc, uint64_t v) noexcept {
  unsigned char carry = _addcarry_u64(0, acc.lo, v, &acc.lo);
  _addcarry_u64(carry, acc.hi, 0, &acc.hi);
}

inline uint64_t shr128(Uint128 v, unsigned shift) noexcept {
  return __shiftright128(v.lo, v.hi, static_cast<unsigned char>(shift));
}

// Constant-time 44-bit limb 64-bit Poly1305 state (poly1305-donna-64)
struct Poly1305State {
  uint64_t r[3]{};
  uint64_t h[3]{};
  uint64_t pad[2]{};
  uint8_t buf[16]{};
  size_t leftover = 0;

  void init(const uint8_t key32[32]) noexcept {
    const uint64_t t0 = loadLe64(&key32[0]) & 0x0ffffffc0fffffffULL;
    const uint64_t t1 = loadLe64(&key32[8]) & 0x0ffffffc0ffffffcULL;

    r[0] = t0 & 0xfffffffffffULL;
    r[1] = ((t0 >> 44) | (t1 << 20)) & 0xfffffffffffULL;
    r[2] = (t1 >> 24) & 0x3ffffffffffULL;

    h[0] = 0;
    h[1] = 0;
    h[2] = 0;
    pad[0] = loadLe64(&key32[16]);
    pad[1] = loadLe64(&key32[24]);
    leftover = 0;
  }

  void blocks(const uint8_t* m, size_t bytes, uint64_t hibitShift40) noexcept {
    const uint64_t r0 = r[0], r1 = r[1], r2 = r[2];
    const uint64_t s1 = r1 * 20ULL;
    const uint64_t s2 = r2 * 20ULL;
    uint64_t h0 = h[0], h1 = h[1], h2 = h[2];

    while (bytes >= 16) {
      const uint64_t t0 = loadLe64(m + 0);
      const uint64_t t1 = loadLe64(m + 8);

      h0 += t0 & 0xfffffffffffULL;
      h1 += ((t0 >> 44) | (t1 << 20)) & 0xfffffffffffULL;
      h2 += ((t1 >> 24) & 0x3ffffffffffULL) | hibitShift40;

      Uint128 d0 = mul64(h0, r0);
      add128(d0, mul64(h1, s2));
      add128(d0, mul64(h2, s1));

      Uint128 d1 = mul64(h0, r1);
      add128(d1, mul64(h1, r0));
      add128(d1, mul64(h2, s2));

      Uint128 d2 = mul64(h0, r2);
      add128(d2, mul64(h1, r1));
      add128(d2, mul64(h2, r0));

      uint64_t c = shr128(d0, 44);
      h0 = d0.lo & 0xfffffffffffULL;
      addU64To128(d1, c);
      c = shr128(d1, 44);
      h1 = d1.lo & 0xfffffffffffULL;
      addU64To128(d2, c);
      c = shr128(d2, 42);
      h2 = d2.lo & 0x3ffffffffffULL;

      h0 += c * 5ULL;
      c = h0 >> 44;
      h0 &= 0xfffffffffffULL;
      h1 += c;

      m += 16;
      bytes -= 16;
    }

    h[0] = h0;
    h[1] = h1;
    h[2] = h2;
  }

  void update(const uint8_t* m, size_t bytes) noexcept {
    if (!m || bytes == 0) return;
    constexpr uint64_t kHibit = 1ULL << 40;
    if (leftover > 0) {
      const size_t want = std::min(16 - leftover, bytes);
      std::memcpy(buf + leftover, m, want);
      m += want;
      bytes -= want;
      leftover += want;
      if (leftover < 16) return;
      blocks(buf, 16, kHibit);
      leftover = 0;
    }
    if (bytes >= 16) {
      const size_t want = bytes & ~size_t{15};
      blocks(m, want, kHibit);
      m += want;
      bytes -= want;
    }
    if (bytes > 0) {
      std::memcpy(buf, m, bytes);
      leftover = bytes;
    }
  }

  void finish(uint8_t mac[16]) noexcept {
    if (leftover > 0) {
      buf[leftover++] = 1;
      while (leftover < 16) buf[leftover++] = 0;
      blocks(buf, 16, 0);
    }

    uint64_t h0 = h[0], h1 = h[1], h2 = h[2];
    uint64_t c = h1 >> 44; h1 &= 0xfffffffffffULL;
    h2 += c; c = h2 >> 42; h2 &= 0x3ffffffffffULL;
    h0 += c * 5ULL; c = h0 >> 44; h0 &= 0xfffffffffffULL;
    h1 += c; c = h1 >> 44; h1 &= 0xfffffffffffULL;
    h2 += c; c = h2 >> 42; h2 &= 0x3ffffffffffULL;
    h0 += c * 5ULL; c = h0 >> 44; h0 &= 0xfffffffffffULL;
    h1 += c;

    uint64_t g0 = h0 + 5ULL; c = g0 >> 44; g0 &= 0xfffffffffffULL;
    uint64_t g1 = h1 + c; c = g1 >> 44; g1 &= 0xfffffffffffULL;
    const uint64_t g2 = h2 + c - (1ULL << 42);

    uint64_t mask = (g2 >> 63) - 1ULL;
    g0 &= mask; g1 &= mask;
    const uint64_t g2Masked = g2 & mask;
    mask = ~mask;
    h0 = (h0 & mask) | g0;
    h1 = (h1 & mask) | g1;
    h2 = (h2 & mask) | g2Masked;

    const uint64_t f0 = (h0 | (h1 << 44));
    const uint64_t f1 = ((h1 >> 20) | (h2 << 24));

    uint64_t out0 = 0, out1 = 0;
    unsigned char carry = _addcarry_u64(0, f0, pad[0], &out0);
    _addcarry_u64(carry, f1, pad[1], &out1);

    storeLe64(mac + 0, out0);
    storeLe64(mac + 8, out1);

    ::SecureZeroMemory(this, sizeof(*this));
  }
};

void computeAeadTag(
    const uint8_t polyKey[32],
    const uint8_t* aad,
    size_t aadLen,
    const uint8_t* ciphertext,
    size_t ctLen,
    uint8_t outTag[16]) noexcept {
  static constexpr uint8_t kZeros[16]{};
  Poly1305State poly;
  poly.init(polyKey);

  if (aad && aadLen > 0) {
    poly.update(aad, aadLen);
    const size_t padAad = (16 - (aadLen & 15)) & 15;
    if (padAad > 0) poly.update(kZeros, padAad);
  }
  if (ciphertext && ctLen > 0) {
    poly.update(ciphertext, ctLen);
    const size_t padCt = (16 - (ctLen & 15)) & 15;
    if (padCt > 0) poly.update(kZeros, padCt);
  }

  uint8_t lens[16];
  storeLe64(lens, static_cast<uint64_t>(aadLen));
  storeLe64(lens + 8, static_cast<uint64_t>(ctLen));
  poly.update(lens, sizeof(lens));
  poly.finish(outTag);
}

bool constantTimeEqual16(const uint8_t a[16], const uint8_t b[16]) noexcept {
  volatile uint8_t diff = 0;
  for (size_t i = 0; i < 16; ++i) {
    diff = static_cast<uint8_t>(diff | static_cast<uint8_t>(a[i] ^ b[i]));
  }
  return diff == 0;
}

}  // namespace

extern "C" {

AINET_API int32_t AINET_CALL ainet_chacha20_poly1305_encrypt(
    const uint8_t* key32,
    const uint8_t* nonce12,
    const uint8_t* aad,
    size_t aad_len,
    const uint8_t* plaintext,
    size_t plaintext_len,
    uint8_t* out_ciphertext,
    uint8_t* out_tag16) {
  if (!key32 || !nonce12 || !out_tag16) return AINET_ERR_INVALID_ARG;
  if (plaintext_len > 0 && (!plaintext || !out_ciphertext)) return AINET_ERR_INVALID_ARG;
  if (aad_len > 0 && !aad) return AINET_ERR_INVALID_ARG;

  uint32_t kw[8]{};
  uint32_t nw[3]{};
  for (int i = 0; i < 8; ++i) kw[i] = loadLe32(key32 + i * 4);
  for (int i = 0; i < 3; ++i) nw[i] = loadLe32(nonce12 + i * 4);

  uint8_t otkBlock[64]{};
  chacha20BlockSse2(kw, 0, nw, otkBlock);

  if (plaintext_len > 0) {
    chacha20XorStream(kw, nw, 1, plaintext, out_ciphertext, plaintext_len);
  }
  computeAeadTag(otkBlock, aad, aad_len, out_ciphertext, plaintext_len, out_tag16);

  ::SecureZeroMemory(otkBlock, sizeof(otkBlock));
  ::SecureZeroMemory(kw, sizeof(kw));
  ::SecureZeroMemory(nw, sizeof(nw));
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_chacha20_poly1305_decrypt(
    const uint8_t* key32,
    const uint8_t* nonce12,
    const uint8_t* aad,
    size_t aad_len,
    const uint8_t* ciphertext,
    size_t ciphertext_len,
    const uint8_t* tag16,
    uint8_t* out_plaintext) {
  if (!key32 || !nonce12 || !tag16) return AINET_ERR_INVALID_ARG;
  if (ciphertext_len > 0 && (!ciphertext || !out_plaintext)) return AINET_ERR_INVALID_ARG;
  if (aad_len > 0 && !aad) return AINET_ERR_INVALID_ARG;

  uint32_t kw[8]{};
  uint32_t nw[3]{};
  for (int i = 0; i < 8; ++i) kw[i] = loadLe32(key32 + i * 4);
  for (int i = 0; i < 3; ++i) nw[i] = loadLe32(nonce12 + i * 4);

  uint8_t otkBlock[64]{};
  chacha20BlockSse2(kw, 0, nw, otkBlock);

  uint8_t computedTag[16]{};
  computeAeadTag(otkBlock, aad, aad_len, ciphertext, ciphertext_len, computedTag);

  const bool valid = constantTimeEqual16(computedTag, tag16);
  ::SecureZeroMemory(otkBlock, sizeof(otkBlock));
  ::SecureZeroMemory(computedTag, sizeof(computedTag));

  if (!valid) {
    ::SecureZeroMemory(kw, sizeof(kw));
    ::SecureZeroMemory(nw, sizeof(nw));
    return AINET_ERR_AUTH_TAG_INVALID;
  }

  if (ciphertext_len > 0) {
    chacha20XorStream(kw, nw, 1, ciphertext, out_plaintext, ciphertext_len);
  }
  ::SecureZeroMemory(kw, sizeof(kw));
  ::SecureZeroMemory(nw, sizeof(nw));
  return AINET_OK;
}

AINET_API void AINET_CALL ainet_zero_memory(void* ptr, size_t len) {
  if (ptr && len > 0) {
    ::SecureZeroMemory(ptr, len);
  }
}

}  // extern "C"
