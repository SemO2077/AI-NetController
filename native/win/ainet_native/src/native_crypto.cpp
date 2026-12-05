#include "ainet_native.h"

#include <windows.h>

#include <emmintrin.h>

#include <algorithm>
#include <cstdint>
#include <cstring>

namespace {

inline uint32_t loadLe32(const uint8_t* p) noexcept {
  return static_cast<uint32_t>(p[0]) |
         (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

inline void storeLe32(uint8_t* p, uint32_t v) noexcept {
  p[0] = static_cast<uint8_t>(v & 0xFFu);
  p[1] = static_cast<uint8_t>((v >> 8) & 0xFFu);
  p[2] = static_cast<uint8_t>((v >> 16) & 0xFFu);
  p[3] = static_cast<uint8_t>((v >> 24) & 0xFFu);
}

inline void storeLe64(uint8_t* p, uint64_t v) noexcept {
  storeLe32(p, static_cast<uint32_t>(v & 0xFFFFFFFFULL));
  storeLe32(p + 4, static_cast<uint32_t>((v >> 32) & 0xFFFFFFFFULL));
}

template <int N>
inline __m128i rotl32(__m128i x) noexcept {
  return _mm_or_si128(_mm_slli_epi32(x, N), _mm_srli_epi32(x, 32 - N));
}

template <>
inline __m128i rotl32<16>(__m128i x) noexcept {
  // Fast 16-bit byte-shuffle rotation in SSE2
  return _mm_shufflelo_epi16(_mm_shufflehi_epi16(x, _MM_SHUFFLE(2, 3, 0, 1)),
                             _MM_SHUFFLE(2, 3, 0, 1));
}

template <>
inline __m128i rotl32<8>(__m128i x) noexcept {
  return _mm_or_si128(_mm_slli_epi32(x, 8), _mm_srli_epi32(x, 24));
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
    // Column round
    quarterRound();
    // Align diagonals
    b = _mm_shuffle_epi32(b, _MM_SHUFFLE(0, 3, 2, 1));
    c = _mm_shuffle_epi32(c, _MM_SHUFFLE(1, 0, 3, 2));
    d = _mm_shuffle_epi32(d, _MM_SHUFFLE(2, 1, 0, 3));
    // Diagonal round
    quarterRound();
    // Restore column alignment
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
  uint8_t block[64]{};
  uint32_t ctr = initialCounter;
  size_t off = 0;

  while (off + 64 <= len) {
    chacha20BlockSse2(keyWords, ctr++, nonceWords, block);
    const __m128i k0 = _mm_loadu_si128(reinterpret_cast<const __m128i*>(block + 0));
    const __m128i k1 = _mm_loadu_si128(reinterpret_cast<const __m128i*>(block + 16));
    const __m128i k2 = _mm_loadu_si128(reinterpret_cast<const __m128i*>(block + 32));
    const __m128i k3 = _mm_loadu_si128(reinterpret_cast<const __m128i*>(block + 48));

    const __m128i m0 = _mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 0));
    const __m128i m1 = _mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 16));
    const __m128i m2 = _mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 32));
    const __m128i m3 = _mm_loadu_si128(reinterpret_cast<const __m128i*>(in + off + 48));

    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 0), _mm_xor_si128(m0, k0));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 16), _mm_xor_si128(m1, k1));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 32), _mm_xor_si128(m2, k2));
    _mm_storeu_si128(reinterpret_cast<__m128i*>(out + off + 48), _mm_xor_si128(m3, k3));
    off += 64;
  }

  if (off < len) {
    chacha20BlockSse2(keyWords, ctr, nonceWords, block);
    for (size_t i = 0; i < len - off; ++i) {
      out[off + i] = in[off + i] ^ block[i];
    }
  }
  ::SecureZeroMemory(block, sizeof(block));
}

// Constant-time 26-bit limb Poly1305 state (poly1305-donna-32)
struct Poly1305State {
  uint32_t r[5]{};
  uint32_t h[5]{};
  uint32_t pad[4]{};
  uint8_t buf[16]{};
  size_t leftover = 0;

  void init(const uint8_t key32[32]) noexcept {
    r[0] = (loadLe32(&key32[0])) & 0x3ffffffu;
    r[1] = (loadLe32(&key32[3]) >> 2) & 0x3ffff03u;
    r[2] = (loadLe32(&key32[6]) >> 4) & 0x3ffc0ffu;
    r[3] = (loadLe32(&key32[9]) >> 6) & 0x3f03fffu;
    r[4] = (loadLe32(&key32[12]) >> 8) & 0x00fffffu;

    std::memset(h, 0, sizeof(h));
    pad[0] = loadLe32(&key32[16]);
    pad[1] = loadLe32(&key32[20]);
    pad[2] = loadLe32(&key32[24]);
    pad[3] = loadLe32(&key32[28]);
    leftover = 0;
  }

  void blocks(const uint8_t* m, size_t bytes, uint32_t hibit) noexcept {
    const uint32_t r0 = r[0], r1 = r[1], r2 = r[2], r3 = r[3], r4 = r[4];
    const uint32_t s1 = r1 * 5u, s2 = r2 * 5u, s3 = r3 * 5u, s4 = r4 * 5u;
    uint32_t h0 = h[0], h1 = h[1], h2 = h[2], h3 = h[3], h4 = h[4];

    while (bytes >= 16) {
      h0 += (loadLe32(m + 0)) & 0x3ffffffu;
      h1 += (loadLe32(m + 3) >> 2) & 0x3ffffffu;
      h2 += (loadLe32(m + 6) >> 4) & 0x3ffffffu;
      h3 += (loadLe32(m + 9) >> 6) & 0x3ffffffu;
      h4 += (loadLe32(m + 12) >> 8) | hibit;

      const uint64_t d0 =
          static_cast<uint64_t>(h0) * r0 + static_cast<uint64_t>(h1) * s4 +
          static_cast<uint64_t>(h2) * s3 + static_cast<uint64_t>(h3) * s2 +
          static_cast<uint64_t>(h4) * s1;
      uint64_t d1 =
          static_cast<uint64_t>(h0) * r1 + static_cast<uint64_t>(h1) * r0 +
          static_cast<uint64_t>(h2) * s4 + static_cast<uint64_t>(h3) * s3 +
          static_cast<uint64_t>(h4) * s2;
      uint64_t d2 =
          static_cast<uint64_t>(h0) * r2 + static_cast<uint64_t>(h1) * r1 +
          static_cast<uint64_t>(h2) * r0 + static_cast<uint64_t>(h3) * s4 +
          static_cast<uint64_t>(h4) * s3;
      uint64_t d3 =
          static_cast<uint64_t>(h0) * r3 + static_cast<uint64_t>(h1) * r2 +
          static_cast<uint64_t>(h2) * r1 + static_cast<uint64_t>(h3) * r0 +
          static_cast<uint64_t>(h4) * s4;
      uint64_t d4 =
          static_cast<uint64_t>(h0) * r4 + static_cast<uint64_t>(h1) * r3 +
          static_cast<uint64_t>(h2) * r2 + static_cast<uint64_t>(h3) * r1 +
          static_cast<uint64_t>(h4) * r0;

      uint32_t c = static_cast<uint32_t>(d0 >> 26); h0 = static_cast<uint32_t>(d0) & 0x3ffffffu;
      d1 += c; c = static_cast<uint32_t>(d1 >> 26); h1 = static_cast<uint32_t>(d1) & 0x3ffffffu;
      d2 += c; c = static_cast<uint32_t>(d2 >> 26); h2 = static_cast<uint32_t>(d2) & 0x3ffffffu;
      d3 += c; c = static_cast<uint32_t>(d3 >> 26); h3 = static_cast<uint32_t>(d3) & 0x3ffffffu;
      d4 += c; c = static_cast<uint32_t>(d4 >> 26); h4 = static_cast<uint32_t>(d4) & 0x3ffffffu;
      h0 += c * 5u; c = h0 >> 26; h0 &= 0x3ffffffu;
      h1 += c;

      m += 16;
      bytes -= 16;
    }

    h[0] = h0; h[1] = h1; h[2] = h2; h[3] = h3; h[4] = h4;
  }

  void update(const uint8_t* m, size_t bytes) noexcept {
    if (!m || bytes == 0) return;
    if (leftover > 0) {
      const size_t want = std::min(16 - leftover, bytes);
      std::memcpy(buf + leftover, m, want);
      m += want;
      bytes -= want;
      leftover += want;
      if (leftover < 16) return;
      blocks(buf, 16, 1u << 24);
      leftover = 0;
    }
    if (bytes >= 16) {
      const size_t want = bytes & ~size_t{15};
      blocks(m, want, 1u << 24);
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

    uint32_t h0 = h[0], h1 = h[1], h2 = h[2], h3 = h[3], h4 = h[4];
    uint32_t c = h1 >> 26; h1 &= 0x3ffffffu;
    h2 += c; c = h2 >> 26; h2 &= 0x3ffffffu;
    h3 += c; c = h3 >> 26; h3 &= 0x3ffffffu;
    h4 += c; c = h4 >> 26; h4 &= 0x3ffffffu;
    h0 += c * 5u; c = h0 >> 26; h0 &= 0x3ffffffu;
    h1 += c;

    uint32_t g0 = h0 + 5u; c = g0 >> 26; g0 &= 0x3ffffffu;
    uint32_t g1 = h1 + c; c = g1 >> 26; g1 &= 0x3ffffffu;
    uint32_t g2 = h2 + c; c = g2 >> 26; g2 &= 0x3ffffffu;
    uint32_t g3 = h3 + c; c = g3 >> 26; g3 &= 0x3ffffffu;
    uint32_t g4 = h4 + c - (1u << 26);

    uint32_t mask = (g4 >> 31) - 1u;
    g0 &= mask; g1 &= mask; g2 &= mask; g3 &= mask; g4 &= mask;
    mask = ~mask;
    h0 = (h0 & mask) | g0;
    h1 = (h1 & mask) | g1;
    h2 = (h2 & mask) | g2;
    h3 = (h3 & mask) | g3;
    h4 = (h4 & mask) | g4;

    h0 = (h0 | (h1 << 26)) & 0xffffffffu;
    h1 = ((h1 >> 6) | (h2 << 20)) & 0xffffffffu;
    h2 = ((h2 >> 12) | (h3 << 14)) & 0xffffffffu;
    h3 = ((h3 >> 18) | (h4 << 8)) & 0xffffffffu;

    uint64_t f = static_cast<uint64_t>(h0) + pad[0];
    h0 = static_cast<uint32_t>(f);
    f = static_cast<uint64_t>(h1) + pad[1] + (f >> 32);
    h1 = static_cast<uint32_t>(f);
    f = static_cast<uint64_t>(h2) + pad[2] + (f >> 32);
    h2 = static_cast<uint32_t>(f);
    f = static_cast<uint64_t>(h3) + pad[3] + (f >> 32);
    h3 = static_cast<uint32_t>(f);

    storeLe32(mac + 0, h0);
    storeLe32(mac + 4, h1);
    storeLe32(mac + 8, h2);
    storeLe32(mac + 12, h3);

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
