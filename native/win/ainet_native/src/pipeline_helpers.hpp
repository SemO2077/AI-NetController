#pragma once

#include "ainet_native.h"

#include <windows.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <utility>
#include <vector>

namespace ainet::detail {

// --------------------------------------------------------------------------
// SendInput Virtual Desktop Coordinate Normalization (0..65535 exact endpoints)
// --------------------------------------------------------------------------
inline void computeVirtualDesktopCoords(
    int32_t x,
    int32_t y,
    int32_t vx,
    int32_t vy,
    int32_t vw,
    int32_t vh,
    int32_t isNormalized,
    LONG& outNx,
    LONG& outNy) noexcept {
  if (isNormalized) {
    outNx = std::clamp<LONG>(x, 0, 65535);
    outNy = std::clamp<LONG>(y, 0, 65535);
    return;
  }
  const int64_t safeW = std::max<int64_t>(1, vw);
  const int64_t safeH = std::max<int64_t>(1, vh);
  const int64_t spanX = (safeW > 1) ? (safeW - 1) : 1;
  const int64_t spanY = (safeH > 1) ? (safeH - 1) : 1;

  const int64_t relX = static_cast<int64_t>(x) - static_cast<int64_t>(vx);
  const int64_t relY = static_cast<int64_t>(y) - static_cast<int64_t>(vy);
  const int64_t nx = (relX >= 0)
      ? ((relX * 65535LL + (spanX / 2)) / spanX)
      : ((relX * 65535LL - (spanX / 2)) / spanX);
  const int64_t ny = (relY >= 0)
      ? ((relY * 65535LL + (spanY / 2)) / spanY)
      : ((relY * 65535LL - (spanY / 2)) / spanY);
  outNx = static_cast<LONG>(std::clamp<int64_t>(nx, 0, 65535));
  outNy = static_cast<LONG>(std::clamp<int64_t>(ny, 0, 65535));
}

// --------------------------------------------------------------------------
// Strict Cursor Source/Dest Rect Clipping for D3D11 VideoProcessorBlt
// --------------------------------------------------------------------------
inline bool clipCursorRects(
    int32_t rawX,
    int32_t rawY,
    uint32_t cursorW,
    uint32_t cursorH,
    int32_t outW,
    int32_t outH,
    int32_t encW,
    int32_t encH,
    RECT& outSrc,
    RECT& outDst) noexcept {
  outSrc = {0, 0, 0, 0};
  outDst = {0, 0, 0, 0};
  if (cursorW == 0 || cursorH == 0 || outW <= 0 || outH <= 0 || encW <= 0 || encH <= 0) {
    return false;
  }

  const double sx = static_cast<double>(encW) / static_cast<double>(outW);
  const double sy = static_cast<double>(encH) / static_cast<double>(outH);
  const int32_t dx0 = static_cast<int32_t>(std::lround(rawX * sx));
  const int32_t dy0 = static_cast<int32_t>(std::lround(rawY * sy));
  const int32_t dw = std::max<int32_t>(1, static_cast<int32_t>(std::lround(cursorW * sx)));
  const int32_t dh = std::max<int32_t>(1, static_cast<int32_t>(std::lround(cursorH * sy)));
  const int32_t dx1 = dx0 + dw;
  const int32_t dy1 = dy0 + dh;

  if (dx1 <= 0 || dy1 <= 0 || dx0 >= encW || dy0 >= encH) {
    return false;
  }

  const int32_t cdx0 = std::clamp<int32_t>(dx0, 0, encW);
  const int32_t cdy0 = std::clamp<int32_t>(dy0, 0, encH);
  const int32_t cdx1 = std::clamp<int32_t>(dx1, 0, encW);
  const int32_t cdy1 = std::clamp<int32_t>(dy1, 0, encH);
  if (cdx1 <= cdx0 || cdy1 <= cdy0) {
    return false;
  }

  const double invSx = static_cast<double>(cursorW) / static_cast<double>(dw);
  const double invSy = static_cast<double>(cursorH) / static_cast<double>(dh);
  const int32_t cw = static_cast<int32_t>(cursorW);
  const int32_t ch = static_cast<int32_t>(cursorH);

  const int32_t csx0 = std::clamp<int32_t>(
      static_cast<int32_t>(std::lround((cdx0 - dx0) * invSx)), 0, cw);
  const int32_t csy0 = std::clamp<int32_t>(
      static_cast<int32_t>(std::lround((cdy0 - dy0) * invSy)), 0, ch);
  const int32_t csx1 = std::clamp<int32_t>(
      static_cast<int32_t>(std::lround((cdx1 - dx0) * invSx)), csx0, cw);
  const int32_t csy1 = std::clamp<int32_t>(
      static_cast<int32_t>(std::lround((cdy1 - dy0) * invSy)), csy0, ch);
  if (csx1 <= csx0 || csy1 <= csy0) {
    return false;
  }

  outSrc = {csx0, csy0, csx1, csy1};
  outDst = {cdx0, cdy0, cdx1, cdy1};
  return true;
}

// --------------------------------------------------------------------------
// Dirty Rectangle Coalescing (up to 32 individual tiles)
// --------------------------------------------------------------------------
struct Box {
  int32_t x0, y0, x1, y1;
  int64_t area() const noexcept {
    return static_cast<int64_t>(x1 - x0) * static_cast<int64_t>(y1 - y0);
  }
};

inline void coalesceDirtyRectsScratch(
    const std::vector<AinetDirtyRect>& raw,
    int32_t frameW,
    int32_t frameH,
    std::vector<Box>& boxes,
    std::vector<Box>& merged,
    std::vector<AinetDirtyRect>& out,
    int32_t align = 16,
    int32_t pad = 2,
    size_t maxTiles = 32,
    double maxAreaRatio = 0.55,
    bool* outFullFrame = nullptr) {
  out.clear();
  if (outFullFrame) *outFullFrame = false;
  if (frameW <= 0 || frameH <= 0) {
    if (outFullFrame) *outFullFrame = true;
    return;
  }
  if (raw.empty()) {
    return;
  }

  boxes.clear();
  for (const auto& r : raw) {
    if (r.width <= 0 || r.height <= 0) continue;
    int32_t x0 = std::max<int32_t>(0, r.x - pad);
    int32_t y0 = std::max<int32_t>(0, r.y - pad);
    int32_t x1 = std::min<int32_t>(frameW, r.x + r.width + pad);
    int32_t y1 = std::min<int32_t>(frameH, r.y + r.height + pad);
    if (align > 1) {
      x0 = (x0 / align) * align;
      y0 = (y0 / align) * align;
      x1 = std::min<int32_t>(frameW, ((x1 + align - 1) / align) * align);
      y1 = std::min<int32_t>(frameH, ((y1 + align - 1) / align) * align);
    }
    if (x1 > x0 && y1 > y0) {
      boxes.push_back({x0, y0, x1, y1});
    }
  }
  if (boxes.empty()) return;

  const int64_t slack = static_cast<int64_t>(align) * align * 2;
  bool changed = true;
  while (changed && boxes.size() > 1) {
    changed = false;
    std::sort(boxes.begin(), boxes.end(), [](const Box& a, const Box& b) {
      return (a.y0 != b.y0) ? (a.y0 < b.y0) : (a.x0 < b.x0);
    });
    merged.clear();
    for (const auto& b : boxes) {
      bool didMerge = false;
      const int64_t bArea = b.area();
      for (auto& m : merged) {
        const int32_t ux0 = std::min(m.x0, b.x0);
        const int32_t uy0 = std::min(m.y0, b.y0);
        const int32_t ux1 = std::max(m.x1, b.x1);
        const int32_t uy1 = std::max(m.y1, b.y1);
        const int64_t uArea = static_cast<int64_t>(ux1 - ux0) * (uy1 - uy0);
        if (uArea <= m.area() + bArea + slack) {
          m = {ux0, uy0, ux1, uy1};
          didMerge = true;
          changed = true;
          break;
        }
      }
      if (!didMerge) merged.push_back(b);
    }
    boxes.swap(merged);
  }

  while (boxes.size() > maxTiles) {
    size_t bestI = 0, bestJ = 1;
    int64_t bestWaste = INT64_MAX;
    for (size_t i = 0; i < boxes.size(); ++i) {
      for (size_t j = i + 1; j < boxes.size(); ++j) {
        const int32_t ux0 = std::min(boxes[i].x0, boxes[j].x0);
        const int32_t uy0 = std::min(boxes[i].y0, boxes[j].y0);
        const int32_t ux1 = std::max(boxes[i].x1, boxes[j].x1);
        const int32_t uy1 = std::max(boxes[i].y1, boxes[j].y1);
        const int64_t waste =
            static_cast<int64_t>(ux1 - ux0) * (uy1 - uy0) - (boxes[i].area() + boxes[j].area());
        if (waste < bestWaste) {
          bestWaste = waste;
          bestI = i;
          bestJ = j;
        }
      }
    }
    boxes[bestI].x0 = std::min(boxes[bestI].x0, boxes[bestJ].x0);
    boxes[bestI].y0 = std::min(boxes[bestI].y0, boxes[bestJ].y0);
    boxes[bestI].x1 = std::max(boxes[bestI].x1, boxes[bestJ].x1);
    boxes[bestI].y1 = std::max(boxes[bestI].y1, boxes[bestJ].y1);
    boxes.erase(boxes.begin() + static_cast<ptrdiff_t>(bestJ));
  }

  int64_t dirtyArea = 0;
  for (const auto& b : boxes) dirtyArea += b.area();
  const int64_t frameArea = static_cast<int64_t>(frameW) * frameH;
  if (dirtyArea > static_cast<int64_t>(static_cast<double>(frameArea) * maxAreaRatio)) {
    if (outFullFrame) *outFullFrame = true;
    return;
  }

  for (const auto& b : boxes) {
    out.push_back({b.x0, b.y0, b.x1 - b.x0, b.y1 - b.y0});
  }
}

// --------------------------------------------------------------------------
// Annex-B NALU Splitter & H.264 / HEVC Parameter-Set Normalizer
// (Never emits parameter-set-only AUs as delta frames; pairs with next VCL.)
// --------------------------------------------------------------------------
struct NaluSpan {
  size_t offset;
  size_t length;
};

struct NaluScratch {
  std::vector<std::pair<size_t, size_t>> starts;
  std::vector<NaluSpan> spans;
  std::vector<NaluSpan> other;
};

inline void findAnnexBNalusScratch(
    const uint8_t* data,
    size_t len,
    std::vector<std::pair<size_t, size_t>>& starts,
    std::vector<NaluSpan>& nalus) {
  starts.clear();
  nalus.clear();
  if (!data || len < 4) return;

  size_t i = 0;
  while (i + 2 < len) {
    if (data[i] == 0 && data[i + 1] == 0) {
      if (i + 3 < len && data[i + 2] == 0 && data[i + 3] == 1) {
        starts.emplace_back(i, 4);
        i += 4;
        continue;
      }
      if (data[i + 2] == 1) {
        starts.emplace_back(i, 3);
        i += 3;
        continue;
      }
    }
    ++i;
  }

  for (size_t idx = 0; idx < starts.size(); ++idx) {
    const size_t bodyStart = starts[idx].first + starts[idx].second;
    const size_t bodyEnd = (idx + 1 < starts.size()) ? starts[idx + 1].first : len;
    if (bodyEnd > bodyStart) {
      nalus.push_back({bodyStart, bodyEnd - bodyStart});
    }
  }
}

inline void appendAnnexBNal(std::vector<uint8_t>& out, const uint8_t* nal, size_t len) {
  static constexpr uint8_t kSc4[4] = {0x00, 0x00, 0x00, 0x01};
  out.insert(out.end(), kSc4, kSc4 + 4);
  out.insert(out.end(), nal, nal + len);
}

inline bool normalizeAccessUnit(
    int32_t codec,
    const uint8_t* raw,
    size_t rawLen,
    std::vector<uint8_t>& cachedVps,
    std::vector<uint8_t>& cachedSps,
    std::vector<uint8_t>& cachedPps,
    NaluScratch& scratch,
    std::vector<uint8_t>& outNorm,
    bool& outIsKeyframe,
    bool* outHasSlice = nullptr,
    bool* ioPendingParamSets = nullptr) {
  outNorm.clear();
  outIsKeyframe = false;
  if (outHasSlice) *outHasSlice = false;
  if (!raw || rawLen == 0) return false;

  findAnnexBNalusScratch(raw, rawLen, scratch.starts, scratch.spans);
  if (scratch.spans.empty()) {
    outNorm.assign(raw, raw + rawLen);
    if (outHasSlice) *outHasSlice = true;
    return true;
  }

  bool hasSlice = false;
  bool updatedParamSets = false;
  scratch.other.clear();
  for (const auto& s : scratch.spans) {
    const uint8_t b0 = raw[s.offset];
    if (codec == AINET_CODEC_HEVC) {
      const uint8_t nalType = static_cast<uint8_t>((b0 >> 1) & 0x3F);
      if (nalType == 32) {
        cachedVps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 33) {
        cachedSps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 34) {
        cachedPps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 35) {
        continue;  // Strip HEVC AUD
      } else {
        if (nalType >= 16 && nalType <= 21) outIsKeyframe = true;
        if (nalType <= 31) hasSlice = true;
        scratch.other.push_back(s);
      }
    } else {
      const uint8_t nalType = static_cast<uint8_t>(b0 & 0x1F);
      if (nalType == 7) {
        cachedSps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 8) {
        cachedPps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 9) {
        continue;  // Strip H.264 AUD
      } else {
        if (nalType == 5) outIsKeyframe = true;
        if (nalType >= 1 && nalType <= 5) hasSlice = true;
        scratch.other.push_back(s);
      }
    }
  }

  if (outHasSlice) *outHasSlice = hasSlice;
  if (updatedParamSets && ioPendingParamSets) {
    *ioPendingParamSets = true;
  }

  // Never emit parameter-set-only / non-VCL access units as delta frames.
  if (!hasSlice) {
    return false;
  }

  const bool emitParamSets =
      outIsKeyframe || (ioPendingParamSets && *ioPendingParamSets);
  size_t needed = 0;
  if (emitParamSets) {
    if (codec == AINET_CODEC_HEVC && !cachedVps.empty()) needed += 4 + cachedVps.size();
    if (!cachedSps.empty()) needed += 4 + cachedSps.size();
    if (!cachedPps.empty()) needed += 4 + cachedPps.size();
  }
  for (const auto& s : scratch.other) needed += 4 + s.length;
  if (outNorm.capacity() < needed) outNorm.reserve(needed);

  if (emitParamSets) {
    if (codec == AINET_CODEC_HEVC && !cachedVps.empty()) {
      appendAnnexBNal(outNorm, cachedVps.data(), cachedVps.size());
    }
    if (!cachedSps.empty()) {
      appendAnnexBNal(outNorm, cachedSps.data(), cachedSps.size());
    }
    if (!cachedPps.empty()) {
      appendAnnexBNal(outNorm, cachedPps.data(), cachedPps.size());
    }
    if (ioPendingParamSets) *ioPendingParamSets = false;
  }

  for (const auto& s : scratch.other) {
    appendAnnexBNal(outNorm, raw + s.offset, s.length);
  }
  return !outNorm.empty();
}

inline int32_t normalizeAccessUnitDirect(
    int32_t codec,
    const uint8_t* raw,
    size_t rawLen,
    std::vector<uint8_t>& cachedVps,
    std::vector<uint8_t>& cachedSps,
    std::vector<uint8_t>& cachedPps,
    NaluScratch& scratch,
    uint8_t* outBuf,
    uint32_t outCap,
    uint32_t& outWritten,
    bool& outIsKeyframe,
    bool* outHasSlice = nullptr,
    bool* ioPendingParamSets = nullptr) {
  outWritten = 0;
  outIsKeyframe = false;
  if (outHasSlice) *outHasSlice = false;
  if (!raw || rawLen == 0) return AINET_STATUS_NEED_MORE;

  findAnnexBNalusScratch(raw, rawLen, scratch.starts, scratch.spans);
  if (scratch.spans.empty()) {
    outWritten = static_cast<uint32_t>(rawLen);
    if (outHasSlice) *outHasSlice = true;
    if (rawLen > outCap) return AINET_ERR_BUFFER_TOO_SMALL;
    std::memcpy(outBuf, raw, rawLen);
    return AINET_OK;
  }

  bool hasSlice = false;
  bool updatedParamSets = false;
  scratch.other.clear();
  for (const auto& s : scratch.spans) {
    const uint8_t b0 = raw[s.offset];
    if (codec == AINET_CODEC_HEVC) {
      const uint8_t nalType = static_cast<uint8_t>((b0 >> 1) & 0x3F);
      if (nalType == 32) {
        cachedVps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 33) {
        cachedSps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 34) {
        cachedPps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 35) {
        continue;
      } else {
        if (nalType >= 16 && nalType <= 21) outIsKeyframe = true;
        if (nalType <= 31) hasSlice = true;
        scratch.other.push_back(s);
      }
    } else {
      const uint8_t nalType = static_cast<uint8_t>(b0 & 0x1F);
      if (nalType == 7) {
        cachedSps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 8) {
        cachedPps.assign(raw + s.offset, raw + s.offset + s.length);
        updatedParamSets = true;
      } else if (nalType == 9) {
        continue;
      } else {
        if (nalType == 5) outIsKeyframe = true;
        if (nalType >= 1 && nalType <= 5) hasSlice = true;
        scratch.other.push_back(s);
      }
    }
  }

  if (outHasSlice) *outHasSlice = hasSlice;
  if (updatedParamSets && ioPendingParamSets) {
    *ioPendingParamSets = true;
  }

  // Buffer parameter-set-only / non-VCL access units until the next VCL slice.
  if (!hasSlice) {
    return AINET_STATUS_NEED_MORE;
  }

  const bool emitParamSets =
      outIsKeyframe || (ioPendingParamSets && *ioPendingParamSets);
  size_t needed = 0;
  if (emitParamSets) {
    if (codec == AINET_CODEC_HEVC && !cachedVps.empty()) needed += 4 + cachedVps.size();
    if (!cachedSps.empty()) needed += 4 + cachedSps.size();
    if (!cachedPps.empty()) needed += 4 + cachedPps.size();
  }
  for (const auto& s : scratch.other) needed += 4 + s.length;
  if (needed == 0) return AINET_STATUS_NEED_MORE;

  outWritten = static_cast<uint32_t>(needed);
  if (needed > outCap) return AINET_ERR_BUFFER_TOO_SMALL;

  size_t pos = 0;
  auto writeNal = [&](const uint8_t* ptr, size_t len) {
    outBuf[pos++] = 0x00;
    outBuf[pos++] = 0x00;
    outBuf[pos++] = 0x00;
    outBuf[pos++] = 0x01;
    std::memcpy(outBuf + pos, ptr, len);
    pos += len;
  };
  if (emitParamSets) {
    if (codec == AINET_CODEC_HEVC && !cachedVps.empty()) {
      writeNal(cachedVps.data(), cachedVps.size());
    }
    if (!cachedSps.empty()) writeNal(cachedSps.data(), cachedSps.size());
    if (!cachedPps.empty()) writeNal(cachedPps.data(), cachedPps.size());
    if (ioPendingParamSets) *ioPendingParamSets = false;
  }
  for (const auto& s : scratch.other) {
    writeNal(raw + s.offset, s.length);
  }
  return AINET_OK;
}

// --------------------------------------------------------------------------
// HDR Half-Float (R16G16B16A16_FLOAT) -> BGRA8 & CPU BGRA -> NV12 Fallback
// --------------------------------------------------------------------------
inline float halfToFloat(uint16_t h) noexcept {
  const uint32_t sign = (static_cast<uint32_t>(h & 0x8000u)) << 16;
  uint32_t exp = (h >> 10) & 0x1Fu;
  uint32_t mant = h & 0x03FFu;
  uint32_t bits = 0;
  if (exp == 0) {
    if (mant == 0) {
      bits = sign;
    } else {
      exp = 1;
      while ((mant & 0x0400u) == 0) {
        mant <<= 1;
        --exp;
      }
      mant &= 0x03FFu;
      bits = sign | ((exp + 112u) << 23) | (mant << 13);
    }
  } else if (exp == 31) {
    bits = sign | 0x7F800000u | (mant << 13);
  } else {
    bits = sign | ((exp + 112u) << 23) | (mant << 13);
  }
  float f = 0.0f;
  std::memcpy(&f, &bits, sizeof(f));
  return f;
}

inline uint8_t linearScRgbToSrgb8(float v) noexcept {
  if (!std::isfinite(v) || v <= 0.0f) return 0;
  // Simple soft shoulder tone-map for HDR peaks > 1.0 (scRGB paper white = 1.0)
  const float mapped = (v <= 1.0f) ? v : (v / (1.0f + (v - 1.0f) * 0.5f));
  const float clamped = std::clamp(mapped, 0.0f, 1.0f);
  const float srgb = (clamped <= 0.0031308f)
      ? (clamped * 12.92f)
      : (1.055f * std::pow(clamped, 1.0f / 2.4f) - 0.055f);
  return static_cast<uint8_t>(std::clamp(std::lround(srgb * 255.0f), 0L, 255L));
}

inline void convertRgbaF16ToBgra8(
    const uint8_t* src,
    uint32_t srcPitch,
    uint32_t width,
    uint32_t height,
    uint8_t* dstBgra,
    uint32_t dstPitch) noexcept {
  for (uint32_t y = 0; y < height; ++y) {
    const auto* sr = reinterpret_cast<const uint16_t*>(src + static_cast<size_t>(y) * srcPitch);
    uint8_t* dr = dstBgra + static_cast<size_t>(y) * dstPitch;
    for (uint32_t x = 0; x < width; ++x) {
      const float r = halfToFloat(sr[x * 4 + 0]);
      const float g = halfToFloat(sr[x * 4 + 1]);
      const float b = halfToFloat(sr[x * 4 + 2]);
      dr[x * 4 + 0] = linearScRgbToSrgb8(b);
      dr[x * 4 + 1] = linearScRgbToSrgb8(g);
      dr[x * 4 + 2] = linearScRgbToSrgb8(r);
      dr[x * 4 + 3] = 255;
    }
  }
}

inline void compositeCursorOntoBgra(
    uint8_t* dstBgra,
    uint32_t dstW,
    uint32_t dstH,
    uint32_t dstPitch,
    const uint8_t* cursorBgra,
    uint32_t cursorW,
    uint32_t cursorH,
    int32_t rawX,
    int32_t rawY,
    int32_t outW,
    int32_t outH) noexcept {
  RECT cSrc{};
  RECT cDst{};
  if (!cursorBgra || !clipCursorRects(
          rawX, rawY, cursorW, cursorH, outW, outH,
          static_cast<int32_t>(dstW), static_cast<int32_t>(dstH), cSrc, cDst)) {
    return;
  }
  const int32_t dw = cDst.right - cDst.left;
  const int32_t dh = cDst.bottom - cDst.top;
  const int32_t sw = cSrc.right - cSrc.left;
  const int32_t sh = cSrc.bottom - cSrc.top;
  for (int32_t dy = 0; dy < dh; ++dy) {
    const int32_t cy = cSrc.top + (dy * sh) / dh;
    const uint8_t* crow = cursorBgra + static_cast<size_t>(cy) * cursorW * 4;
    uint8_t* drow = dstBgra + static_cast<size_t>(cDst.top + dy) * dstPitch;
    for (int32_t dx = 0; dx < dw; ++dx) {
      const int32_t cx = cSrc.left + (dx * sw) / dw;
      const uint8_t* sp = crow + static_cast<size_t>(cx) * 4;
      const uint32_t a = sp[3];
      if (a == 0) continue;
      uint8_t* dp = drow + static_cast<size_t>(cDst.left + dx) * 4;
      if (a == 255) {
        dp[0] = sp[0];
        dp[1] = sp[1];
        dp[2] = sp[2];
        dp[3] = 255;
      } else {
        const uint32_t inv = 255 - a;
        dp[0] = static_cast<uint8_t>((sp[0] * a + dp[0] * inv + 127) / 255);
        dp[1] = static_cast<uint8_t>((sp[1] * a + dp[1] * inv + 127) / 255);
        dp[2] = static_cast<uint8_t>((sp[2] * a + dp[2] * inv + 127) / 255);
        dp[3] = 255;
      }
    }
  }
}

// Converts BGRA (or RGBA when isRgba=true) to studio-range BT.709 NV12 on CPU.
inline void convertBgraToNv12Cpu(
    const uint8_t* src,
    uint32_t srcW,
    uint32_t srcH,
    uint32_t srcPitch,
    bool isRgba,
    uint8_t* dstNv12,
    uint32_t dstW,
    uint32_t dstH) noexcept {
  uint8_t* yPlane = dstNv12;
  uint8_t* uvPlane = dstNv12 + static_cast<size_t>(dstW) * dstH;
  const uint32_t rOff = isRgba ? 0u : 2u;
  const uint32_t bOff = isRgba ? 2u : 0u;

  for (uint32_t y = 0; y < dstH; ++y) {
    const uint32_t sy = (static_cast<uint64_t>(y) * srcH) / dstH;
    const uint8_t* srow = src + static_cast<size_t>(sy) * srcPitch;
    uint8_t* yrow = yPlane + static_cast<size_t>(y) * dstW;
    for (uint32_t x = 0; x < dstW; ++x) {
      const uint32_t sx = (static_cast<uint64_t>(x) * srcW) / dstW;
      const uint8_t* p = srow + static_cast<size_t>(sx) * 4;
      const int r = p[rOff];
      const int g = p[1];
      const int b = p[bOff];
      // Studio-range BT.709 Y = 16 + (47*R + 157*G + 16*B) >> 8
      const int yVal = 16 + ((47 * r + 157 * g + 16 * b + 128) >> 8);
      yrow[x] = static_cast<uint8_t>(std::clamp(yVal, 16, 235));
    }
  }

  for (uint32_t y = 0; y < dstH; y += 2) {
    const uint32_t sy0 = (static_cast<uint64_t>(y) * srcH) / dstH;
    const uint32_t sy1 = std::min<uint32_t>(
        srcH - 1, static_cast<uint32_t>((static_cast<uint64_t>(y + 1) * srcH) / dstH));
    const uint8_t* sr0 = src + static_cast<size_t>(sy0) * srcPitch;
    const uint8_t* sr1 = src + static_cast<size_t>(sy1) * srcPitch;
    uint8_t* uvrow = uvPlane + static_cast<size_t>(y / 2) * dstW;
    for (uint32_t x = 0; x < dstW; x += 2) {
      const uint32_t sx0 = (static_cast<uint64_t>(x) * srcW) / dstW;
      const uint32_t sx1 = std::min<uint32_t>(
          srcW - 1, static_cast<uint32_t>((static_cast<uint64_t>(x + 1) * srcW) / dstW));
      const uint8_t* p00 = sr0 + static_cast<size_t>(sx0) * 4;
      const uint8_t* p01 = sr0 + static_cast<size_t>(sx1) * 4;
      const uint8_t* p10 = sr1 + static_cast<size_t>(sx0) * 4;
      const uint8_t* p11 = sr1 + static_cast<size_t>(sx1) * 4;
      const int r = (p00[rOff] + p01[rOff] + p10[rOff] + p11[rOff] + 2) >> 2;
      const int g = (p00[1] + p01[1] + p10[1] + p11[1] + 2) >> 2;
      const int b = (p00[bOff] + p01[bOff] + p10[bOff] + p11[bOff] + 2) >> 2;
      // Studio-range BT.709 Cb/Cr
      const int uVal = 128 + ((-26 * r - 87 * g + 112 * b + 128) >> 8);
      const int vVal = 128 + ((112 * r - 102 * g - 10 * b + 128) >> 8);
      uvrow[x + 0] = static_cast<uint8_t>(std::clamp(uVal, 16, 240));
      uvrow[x + 1] = static_cast<uint8_t>(std::clamp(vVal, 16, 240));
    }
  }
}

}  // namespace ainet::detail
