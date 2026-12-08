#include <immintrin.h>

#include <cstddef>
#include <cstdint>

namespace ainet::crypto_detail {

// 4-block (256-byte) register-only AVX2 ChaCha20 XOR keystream.
// Compiled in its own translation unit with /arch:AVX2 and invoked only after
// runtime CPUID + XGETBV OSXSAVE verification.
size_t chacha20XorStreamAvx2(
    const uint32_t keyWords[8],
    const uint32_t nonceWords[3],
    uint32_t& ioCounter,
    const uint8_t* in,
    uint8_t* out,
    size_t len) noexcept {
  const __m128i s0_128 = _mm_set_epi32(0x6b206574, 0x79622d32, 0x3320646e, 0x61707865);
  const __m128i s1_128 = _mm_set_epi32(
      static_cast<int>(keyWords[3]), static_cast<int>(keyWords[2]),
      static_cast<int>(keyWords[1]), static_cast<int>(keyWords[0]));
  const __m128i s2_128 = _mm_set_epi32(
      static_cast<int>(keyWords[7]), static_cast<int>(keyWords[6]),
      static_cast<int>(keyWords[5]), static_cast<int>(keyWords[4]));

  const __m256i s0 = _mm256_broadcastsi128_si256(s0_128);
  const __m256i s1 = _mm256_broadcastsi128_si256(s1_128);
  const __m256i s2 = _mm256_broadcastsi128_si256(s2_128);

  const __m256i rot16Mask = _mm256_set_epi8(
      13, 12, 15, 14, 9, 8, 11, 10, 5, 4, 7, 6, 1, 0, 3, 2,
      13, 12, 15, 14, 9, 8, 11, 10, 5, 4, 7, 6, 1, 0, 3, 2);
  const __m256i rot8Mask = _mm256_set_epi8(
      14, 13, 12, 15, 10, 9, 8, 11, 6, 5, 4, 7, 2, 1, 0, 3,
      14, 13, 12, 15, 10, 9, 8, 11, 6, 5, 4, 7, 2, 1, 0, 3);

  auto rotl12 = [](__m256i x) noexcept {
    return _mm256_or_si256(_mm256_slli_epi32(x, 12), _mm256_srli_epi32(x, 20));
  };
  auto rotl7 = [](__m256i x) noexcept {
    return _mm256_or_si256(_mm256_slli_epi32(x, 7), _mm256_srli_epi32(x, 25));
  };

  size_t off = 0;
  uint32_t ctr = ioCounter;

  // Process 4 blocks (256 bytes) per iteration: two 256-bit YMM vectors (lanes 0..3)
  while (off + 256 <= len) {
    const __m256i s3A = _mm256_set_epi32(
        static_cast<int>(nonceWords[2]), static_cast<int>(nonceWords[1]),
        static_cast<int>(nonceWords[0]), static_cast<int>(ctr + 1),
        static_cast<int>(nonceWords[2]), static_cast<int>(nonceWords[1]),
        static_cast<int>(nonceWords[0]), static_cast<int>(ctr));
    const __m256i s3B = _mm256_set_epi32(
        static_cast<int>(nonceWords[2]), static_cast<int>(nonceWords[1]),
        static_cast<int>(nonceWords[0]), static_cast<int>(ctr + 3),
        static_cast<int>(nonceWords[2]), static_cast<int>(nonceWords[1]),
        static_cast<int>(nonceWords[0]), static_cast<int>(ctr + 2));
    ctr += 4;

    __m256i a0 = s0, b0 = s1, c0 = s2, d0 = s3A;
    __m256i a1 = s0, b1 = s1, c1 = s2, d1 = s3B;

    auto qrPair = [&]() noexcept {
      a0 = _mm256_add_epi32(a0, b0);
      a1 = _mm256_add_epi32(a1, b1);
      d0 = _mm256_shuffle_epi8(_mm256_xor_si256(d0, a0), rot16Mask);
      d1 = _mm256_shuffle_epi8(_mm256_xor_si256(d1, a1), rot16Mask);

      c0 = _mm256_add_epi32(c0, d0);
      c1 = _mm256_add_epi32(c1, d1);
      b0 = rotl12(_mm256_xor_si256(b0, c0));
      b1 = rotl12(_mm256_xor_si256(b1, c1));

      a0 = _mm256_add_epi32(a0, b0);
      a1 = _mm256_add_epi32(a1, b1);
      d0 = _mm256_shuffle_epi8(_mm256_xor_si256(d0, a0), rot8Mask);
      d1 = _mm256_shuffle_epi8(_mm256_xor_si256(d1, a1), rot8Mask);

      c0 = _mm256_add_epi32(c0, d0);
      c1 = _mm256_add_epi32(c1, d1);
      b0 = rotl7(_mm256_xor_si256(b0, c0));
      b1 = rotl7(_mm256_xor_si256(b1, c1));
    };

    for (int i = 0; i < 10; ++i) {
      qrPair();
      b0 = _mm256_shuffle_epi32(b0, _MM_SHUFFLE(0, 3, 2, 1));
      c0 = _mm256_shuffle_epi32(c0, _MM_SHUFFLE(1, 0, 3, 2));
      d0 = _mm256_shuffle_epi32(d0, _MM_SHUFFLE(2, 1, 0, 3));
      b1 = _mm256_shuffle_epi32(b1, _MM_SHUFFLE(0, 3, 2, 1));
      c1 = _mm256_shuffle_epi32(c1, _MM_SHUFFLE(1, 0, 3, 2));
      d1 = _mm256_shuffle_epi32(d1, _MM_SHUFFLE(2, 1, 0, 3));

      qrPair();
      b0 = _mm256_shuffle_epi32(b0, _MM_SHUFFLE(2, 1, 0, 3));
      c0 = _mm256_shuffle_epi32(c0, _MM_SHUFFLE(1, 0, 3, 2));
      d0 = _mm256_shuffle_epi32(d0, _MM_SHUFFLE(0, 3, 2, 1));
      b1 = _mm256_shuffle_epi32(b1, _MM_SHUFFLE(2, 1, 0, 3));
      c1 = _mm256_shuffle_epi32(c1, _MM_SHUFFLE(1, 0, 3, 2));
      d1 = _mm256_shuffle_epi32(d1, _MM_SHUFFLE(0, 3, 2, 1));
    }

    a0 = _mm256_add_epi32(a0, s0);
    b0 = _mm256_add_epi32(b0, s1);
    c0 = _mm256_add_epi32(c0, s2);
    d0 = _mm256_add_epi32(d0, s3A);

    a1 = _mm256_add_epi32(a1, s0);
    b1 = _mm256_add_epi32(b1, s1);
    c1 = _mm256_add_epi32(c1, s2);
    d1 = _mm256_add_epi32(d1, s3B);

    // Block 0 (low 128 of a0,b0,c0,d0) & Block 1 (high 128 of a0,b0,c0,d0)
    const __m256i blk0_ab = _mm256_permute2x128_si256(a0, b0, 0x20);
    const __m256i blk0_cd = _mm256_permute2x128_si256(c0, d0, 0x20);
    const __m256i blk1_ab = _mm256_permute2x128_si256(a0, b0, 0x31);
    const __m256i blk1_cd = _mm256_permute2x128_si256(c0, d0, 0x31);

    const __m256i blk2_ab = _mm256_permute2x128_si256(a1, b1, 0x20);
    const __m256i blk2_cd = _mm256_permute2x128_si256(c1, d1, 0x20);
    const __m256i blk3_ab = _mm256_permute2x128_si256(a1, b1, 0x31);
    const __m256i blk3_cd = _mm256_permute2x128_si256(c1, d1, 0x31);

    const __m256i m0 = _mm256_loadu_si256(reinterpret_cast<const __m256i*>(in + off + 0));
    const __m256i m1 = _mm256_loadu_si256(reinterpret_cast<const __m256i*>(in + off + 32));
    const __m256i m2 = _mm256_loadu_si256(reinterpret_cast<const __m256i*>(in + off + 64));
    const __m256i m3 = _mm256_loadu_si256(reinterpret_cast<const __m256i*>(in + off + 96));
    const __m256i m4 = _mm256_loadu_si256(reinterpret_cast<const __m256i*>(in + off + 128));
    const __m256i m5 = _mm256_loadu_si256(reinterpret_cast<const __m256i*>(in + off + 160));
    const __m256i m6 = _mm256_loadu_si256(reinterpret_cast<const __m256i*>(in + off + 192));
    const __m256i m7 = _mm256_loadu_si256(reinterpret_cast<const __m256i*>(in + off + 224));

    _mm256_storeu_si256(reinterpret_cast<__m256i*>(out + off + 0), _mm256_xor_si256(m0, blk0_ab));
    _mm256_storeu_si256(reinterpret_cast<__m256i*>(out + off + 32), _mm256_xor_si256(m1, blk0_cd));
    _mm256_storeu_si256(reinterpret_cast<__m256i*>(out + off + 64), _mm256_xor_si256(m2, blk1_ab));
    _mm256_storeu_si256(reinterpret_cast<__m256i*>(out + off + 96), _mm256_xor_si256(m3, blk1_cd));
    _mm256_storeu_si256(reinterpret_cast<__m256i*>(out + off + 128), _mm256_xor_si256(m4, blk2_ab));
    _mm256_storeu_si256(reinterpret_cast<__m256i*>(out + off + 160), _mm256_xor_si256(m5, blk2_cd));
    _mm256_storeu_si256(reinterpret_cast<__m256i*>(out + off + 192), _mm256_xor_si256(m6, blk3_ab));
    _mm256_storeu_si256(reinterpret_cast<__m256i*>(out + off + 224), _mm256_xor_si256(m7, blk3_cd));

    off += 256;
  }

  ioCounter = ctr;
  return off;
}

}  // namespace ainet::crypto_detail
