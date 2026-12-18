#include "ainet_native.h"
#include "com_raii.hpp"

#include <strmif.h>
#include <codecapi.h>
#include <d3d11.h>
#include <d3d11_1.h>
#include <dxgi1_5.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfobjects.h>
#include <mftransform.h>
#include <wincodec.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

using ainet::detail::ComPtr;
using ainet::detail::CoTaskMemGuard;
using ainet::detail::ThreadComScope;
using ainet::detail::VariantGuard;
using ainet::detail::copyTruncatedUtf8;
using ainet::detail::formatHr;
using ainet::detail::setLastError;
using ainet::detail::wideToUtf8;

constexpr int kDefaultFps = 60;
constexpr int kDefaultBitrateBps = 8'000'000;
constexpr int kNv12PoolSize = 4;
constexpr size_t kOutRingSize = 4;
constexpr size_t kInitialFfiSlotBytes = 2 * 1024 * 1024;
constexpr double kCooldownSeconds = 1.5;

uint64_t packU32Pair(uint32_t hi, uint32_t lo) noexcept {
  return (static_cast<uint64_t>(hi) << 32) | static_cast<uint64_t>(lo);
}

int64_t steadyNowUs() noexcept {
  using namespace std::chrono;
  return duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count();
}

int rotationToDeg(DXGI_MODE_ROTATION rot) noexcept {
  switch (rot) {
    case DXGI_MODE_ROTATION_ROTATE90:  return 90;
    case DXGI_MODE_ROTATION_ROTATE180: return 180;
    case DXGI_MODE_ROTATION_ROTATE270: return 270;
    default:                           return 0;
  }
}

D3D11_VIDEO_PROCESSOR_ROTATION toVpRotation(DXGI_MODE_ROTATION rot) noexcept {
  switch (rot) {
    case DXGI_MODE_ROTATION_ROTATE90:  return D3D11_VIDEO_PROCESSOR_ROTATION_90;
    case DXGI_MODE_ROTATION_ROTATE180: return D3D11_VIDEO_PROCESSOR_ROTATION_180;
    case DXGI_MODE_ROTATION_ROTATE270: return D3D11_VIDEO_PROCESSOR_ROTATION_270;
    default:                           return D3D11_VIDEO_PROCESSOR_ROTATION_IDENTITY;
  }
}

struct EnumCandidate {
  ComPtr<IDXGIAdapter1> adapter;
  ComPtr<IDXGIOutput> output;
  AinetMonitorInfo info{};
  DXGI_MODE_ROTATION dxgi_rotation = DXGI_MODE_ROTATION_IDENTITY;
};

HRESULT enumerateAllOutputs(std::vector<EnumCandidate>& out) {
  out.clear();
  ComPtr<IDXGIFactory1> factory;
  HRESULT hr = ::CreateDXGIFactory1(__uuidof(IDXGIFactory1), factory.ReleaseAndGetVoidAddressOf());
  if (FAILED(hr)) {
    return hr;
  }

  int32_t globalIdx = 0;
  for (UINT aIdx = 0;; ++aIdx) {
    ComPtr<IDXGIAdapter1> adapter;
    HRESULT hrA = factory->EnumAdapters1(aIdx, adapter.ReleaseAndGetAddressOf());
    if (hrA == DXGI_ERROR_NOT_FOUND || !adapter) break;
    if (FAILED(hrA)) continue;

    DXGI_ADAPTER_DESC1 adesc{};
    adapter->GetDesc1(&adesc);
    std::string adapterUtf8 = wideToUtf8(adesc.Description);

    for (UINT oIdx = 0;; ++oIdx) {
      ComPtr<IDXGIOutput> output;
      HRESULT hrO = adapter->EnumOutputs(oIdx, output.ReleaseAndGetAddressOf());
      if (hrO == DXGI_ERROR_NOT_FOUND || !output) break;
      if (FAILED(hrO)) continue;

      DXGI_OUTPUT_DESC odesc{};
      if (FAILED(output->GetDesc(&odesc))) continue;
      if (!odesc.AttachedToDesktop) continue;
      const RECT& r = odesc.DesktopCoordinates;
      if (r.right <= r.left || r.bottom <= r.top) continue;

      EnumCandidate cand;
      cand.adapter = adapter;
      cand.output = output;
      cand.dxgi_rotation = odesc.Rotation;
      cand.info.index = globalIdx++;
      cand.info.adapter_index = static_cast<int32_t>(aIdx);
      cand.info.output_index = static_cast<int32_t>(oIdx);
      cand.info.left = r.left;
      cand.info.top = r.top;
      cand.info.right = r.right;
      cand.info.bottom = r.bottom;
      cand.info.width = r.right - r.left;
      cand.info.height = r.bottom - r.top;
      cand.info.rotation_deg = rotationToDeg(odesc.Rotation);
      cand.info.is_primary = (r.left == 0 && r.top == 0) ? 1 : 0;
      cand.info.is_attached = odesc.AttachedToDesktop ? 1 : 0;
      copyTruncatedUtf8(cand.info.adapter_name, sizeof(cand.info.adapter_name), adapterUtf8);
      copyTruncatedUtf8(cand.info.device_name, sizeof(cand.info.device_name), wideToUtf8(odesc.DeviceName));
      out.push_back(std::move(cand));
    }
  }
  return S_OK;
}

// --------------------------------------------------------------------------
// Dirty Rectangle Coalescing (matches agent/dxgi_capture.py)
// --------------------------------------------------------------------------
struct Box {
  int32_t x0, y0, x1, y1;
  int64_t area() const noexcept {
    return static_cast<int64_t>(x1 - x0) * static_cast<int64_t>(y1 - y0);
  }
};

void coalesceDirtyRectsScratch(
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
// Annex-B NALU Splitter & H.264 / HEVC Parameter-Set Normalizer (Zero-Alloc)
// --------------------------------------------------------------------------
struct NaluSpan {
  size_t offset;
  size_t length;
};

void findAnnexBNalusScratch(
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

void appendAnnexBNal(std::vector<uint8_t>& out, const uint8_t* nal, size_t len) {
  static constexpr uint8_t kSc4[4] = {0x00, 0x00, 0x00, 0x01};
  out.insert(out.end(), kSc4, kSc4 + 4);
  out.insert(out.end(), nal, nal + len);
}

struct NaluScratch {
  std::vector<std::pair<size_t, size_t>> starts;
  std::vector<NaluSpan> spans;
  std::vector<NaluSpan> other;
};

// Normalizes an encoded Annex-B access unit directly into a sink buffer or
// `std::vector<uint8_t>` without per-frame heap allocations.
bool normalizeAccessUnit(
    int32_t codec,
    const uint8_t* raw,
    size_t rawLen,
    std::vector<uint8_t>& cachedVps,
    std::vector<uint8_t>& cachedSps,
    std::vector<uint8_t>& cachedPps,
    NaluScratch& scratch,
    std::vector<uint8_t>& outNorm,
    bool& outIsKeyframe,
    bool* outHasSlice = nullptr) {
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

  scratch.other.clear();
  for (const auto& s : scratch.spans) {
    const uint8_t b0 = raw[s.offset];
    if (codec == AINET_CODEC_HEVC) {
      const uint8_t nalType = static_cast<uint8_t>((b0 >> 1) & 0x3F);
      if (nalType == 32) {
        cachedVps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 33) {
        cachedSps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 34) {
        cachedPps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 35) {
        continue;  // Strip HEVC AUD
      } else {
        if (nalType >= 16 && nalType <= 21) outIsKeyframe = true;
        if (nalType <= 31 && outHasSlice) *outHasSlice = true;
        scratch.other.push_back(s);
      }
    } else {
      const uint8_t nalType = static_cast<uint8_t>(b0 & 0x1F);
      if (nalType == 7) {
        cachedSps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 8) {
        cachedPps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 9) {
        continue;  // Strip H.264 AUD
      } else {
        if (nalType == 5) outIsKeyframe = true;
        if (nalType >= 1 && nalType <= 5 && outHasSlice) *outHasSlice = true;
        scratch.other.push_back(s);
      }
    }
  }

  // Exact capacity reservation eliminates vector reallocations during append
  size_t needed = 0;
  if (outIsKeyframe) {
    if (codec == AINET_CODEC_HEVC && !cachedVps.empty()) needed += 4 + cachedVps.size();
    if (!cachedSps.empty()) needed += 4 + cachedSps.size();
    if (!cachedPps.empty()) needed += 4 + cachedPps.size();
  }
  for (const auto& s : scratch.other) needed += 4 + s.length;
  if (outNorm.capacity() < needed) outNorm.reserve(needed);

  if (outIsKeyframe) {
    if (codec == AINET_CODEC_HEVC && !cachedVps.empty()) {
      appendAnnexBNal(outNorm, cachedVps.data(), cachedVps.size());
    }
    if (!cachedSps.empty()) {
      appendAnnexBNal(outNorm, cachedSps.data(), cachedSps.size());
    }
    if (!cachedPps.empty()) {
      appendAnnexBNal(outNorm, cachedPps.data(), cachedPps.size());
    }
  }

  for (const auto& s : scratch.other) {
    appendAnnexBNal(outNorm, raw + s.offset, s.length);
  }

  if (outNorm.empty()) {
    if (codec == AINET_CODEC_HEVC && !cachedVps.empty()) {
      appendAnnexBNal(outNorm, cachedVps.data(), cachedVps.size());
    }
    if (!cachedSps.empty()) {
      appendAnnexBNal(outNorm, cachedSps.data(), cachedSps.size());
    }
    if (!cachedPps.empty()) {
      appendAnnexBNal(outNorm, cachedPps.data(), cachedPps.size());
    }
  }
  return !outNorm.empty();
}

// Writes normalized NALUs directly into a caller-provided FFI buffer (`outBuf`)
// with zero intermediate vector copy when `outCap` suffices.
int32_t normalizeAccessUnitDirect(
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
    bool* outHasSlice = nullptr) {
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

  scratch.other.clear();
  for (const auto& s : scratch.spans) {
    const uint8_t b0 = raw[s.offset];
    if (codec == AINET_CODEC_HEVC) {
      const uint8_t nalType = static_cast<uint8_t>((b0 >> 1) & 0x3F);
      if (nalType == 32) {
        cachedVps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 33) {
        cachedSps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 34) {
        cachedPps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 35) {
        continue;
      } else {
        if (nalType >= 16 && nalType <= 21) outIsKeyframe = true;
        if (nalType <= 31 && outHasSlice) *outHasSlice = true;
        scratch.other.push_back(s);
      }
    } else {
      const uint8_t nalType = static_cast<uint8_t>(b0 & 0x1F);
      if (nalType == 7) {
        cachedSps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 8) {
        cachedPps.assign(raw + s.offset, raw + s.offset + s.length);
      } else if (nalType == 9) {
        continue;
      } else {
        if (nalType == 5) outIsKeyframe = true;
        if (nalType >= 1 && nalType <= 5 && outHasSlice) *outHasSlice = true;
        scratch.other.push_back(s);
      }
    }
  }

  size_t needed = 0;
  const bool emitParamSets = outIsKeyframe || scratch.other.empty();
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
  }
  for (const auto& s : scratch.other) {
    writeNal(raw + s.offset, s.length);
  }
  return AINET_OK;
}

// --------------------------------------------------------------------------
// WIC JPEG Encoder (BGRA memory -> JPEG byte buffer)
// --------------------------------------------------------------------------
HRESULT encodeBgraToJpeg(
    IWICImagingFactory* wicFactory,
    const uint8_t* bgra,
    uint32_t width,
    uint32_t height,
    uint32_t stride,
    int32_t qualityPercent,
    uint8_t* outBuf,
    uint32_t outCap,
    uint32_t* outWritten) {
  if (!wicFactory || !bgra || width == 0 || height == 0 || !outBuf || !outWritten) {
    return E_INVALIDARG;
  }
  *outWritten = 0;

  ComPtr<IStream> memStream;
  HRESULT hr = ::CreateStreamOnHGlobal(nullptr, TRUE, memStream.ReleaseAndGetAddressOf());
  if (FAILED(hr)) return hr;

  ComPtr<IWICBitmapEncoder> encoder;
  hr = wicFactory->CreateEncoder(GUID_ContainerFormatJpeg, nullptr, encoder.ReleaseAndGetAddressOf());
  if (FAILED(hr)) return hr;

  hr = encoder->Initialize(memStream.Get(), WICBitmapEncoderNoCache);
  if (FAILED(hr)) return hr;

  ComPtr<IWICBitmapFrameEncode> frame;
  ComPtr<IPropertyBag2> props;
  hr = encoder->CreateNewFrame(frame.ReleaseAndGetAddressOf(), props.ReleaseAndGetAddressOf());
  if (FAILED(hr)) return hr;

  if (props) {
    PROPBAG2 opt{};
    opt.pstrName = const_cast<LPOLESTR>(L"ImageQuality");
    VARIANT var{};
    ::VariantInit(&var);
    var.vt = VT_R4;
    const float q = static_cast<float>(std::clamp(qualityPercent, 10, 100)) / 100.0f;
    var.fltVal = q;
    props->Write(1, &opt, &var);
  }

  hr = frame->Initialize(props.Get());
  if (FAILED(hr)) return hr;

  hr = frame->SetSize(width, height);
  if (FAILED(hr)) return hr;

  WICPixelFormatGUID pf = GUID_WICPixelFormat32bppBGRA;
  hr = frame->SetPixelFormat(&pf);
  if (FAILED(hr)) return hr;

  hr = frame->WritePixels(height, stride, stride * height, const_cast<BYTE*>(bgra));
  if (FAILED(hr)) return hr;

  hr = frame->Commit();
  if (FAILED(hr)) return hr;
  hr = encoder->Commit();
  if (FAILED(hr)) return hr;

  STATSTG stat{};
  hr = memStream->Stat(&stat, STATFLAG_NONAME);
  if (FAILED(hr)) return hr;
  if (stat.cbSize.QuadPart > outCap) {
    *outWritten = static_cast<uint32_t>(
        std::min<uint64_t>(stat.cbSize.QuadPart, UINT32_MAX));
    return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
  }

  LARGE_INTEGER zero{};
  hr = memStream->Seek(zero, STREAM_SEEK_SET, nullptr);
  if (FAILED(hr)) return hr;

  ULONG readBytes = 0;
  hr = memStream->Read(outBuf, static_cast<ULONG>(stat.cbSize.QuadPart), &readBytes);
  if (FAILED(hr)) return hr;
  *outWritten = readBytes;
  return S_OK;
}

}  // namespace

struct AinetCaptureSession {
  std::mutex mu;
  AinetCaptureConfig cfg{};

  // Monitor geometry
  int32_t monitor_index = 0;
  int32_t out_left = 0;
  int32_t out_top = 0;
  int32_t out_width = 0;
  int32_t out_height = 0;
  int32_t enc_width = 0;
  int32_t enc_height = 0;
  DXGI_MODE_ROTATION dxgi_rotation = DXGI_MODE_ROTATION_IDENTITY;
  std::string adapter_name;
  std::string device_name;

  // D3D11 + DXGI Duplication
  ComPtr<ID3D11Device> d3d_device;
  ComPtr<ID3D11DeviceContext> d3d_context;
  ComPtr<IDXGIOutputDuplication> dupl;
  bool has_first_frame = false;
  std::chrono::steady_clock::time_point next_retry_at{};

  // VRAM Video Processor (BGRA + Cursor -> NV12)
  ComPtr<ID3D11VideoDevice> video_device;
  ComPtr<ID3D11VideoContext> video_context;
  ComPtr<ID3D11VideoProcessorEnumerator> vp_enum;
  ComPtr<ID3D11VideoProcessor> vp;
  uint32_t vp_src_w = 0;
  uint32_t vp_src_h = 0;

  // VRAM NV12 surface pool & optional VRAM BGRA VideoProcessor input mirror
  struct Nv12Slot {
    ComPtr<ID3D11Texture2D> tex;
    ComPtr<ID3D11VideoProcessorOutputView> out_view;
  };
  std::vector<Nv12Slot> nv12_pool;
  size_t nv12_slot_idx = 0;
  ComPtr<ID3D11Texture2D> vp_in_mirror_tex;
  ComPtr<ID3D11VideoProcessorInputView> vp_in_mirror_view;
  DXGI_FORMAT vp_in_mirror_fmt = DXGI_FORMAT_UNKNOWN;

  // VRAM Cursor texture (tiny 32x32..128x128 updated only on shape change)
  std::vector<uint8_t> pointer_raw_buf;
  std::vector<uint8_t> pointer_bgra_buf;
  ComPtr<ID3D11Texture2D> cursor_tex;
  ComPtr<ID3D11VideoProcessorInputView> cursor_in_view;
  uint32_t cursor_w = 0;
  uint32_t cursor_h = 0;
  int32_t cursor_hotspot_x = 0;
  int32_t cursor_hotspot_y = 0;
  bool has_cursor_shape = false;

  // Staging textures (used ONLY for dirty-JPEG / explicit thumbnail / SW-MFT fallback)
  ComPtr<ID3D11Texture2D> bgra_staging;
  uint32_t bgra_staging_w = 0;
  uint32_t bgra_staging_h = 0;
  DXGI_FORMAT bgra_staging_fmt = DXGI_FORMAT_UNKNOWN;
  ComPtr<ID3D11Texture2D> nv12_staging;
  std::vector<uint8_t> temp_bgra_buf;
  ComPtr<IWICImagingFactory> wic_factory;

  // Media Foundation Encoder
  bool mf_started = false;
  ComPtr<IMFDXGIDeviceManager> dxgi_manager;
  uint32_t dxgi_reset_token = 0;
  ComPtr<IMFTransform> mft;
  ComPtr<IMFActivate> mft_activate;
  ComPtr<ICodecAPI> codec_api;
  ComPtr<IMFMediaEventGenerator> event_gen;
  bool mft_d3d_aware = false;
  bool mft_is_async = false;
  bool mft_is_hardware = false;
  bool mft_provides_samples = false;
  uint32_t mft_out_buf_size = 1024 * 1024;
  std::string mft_backend_name;

  int32_t need_input_credits = 0;
  int32_t in_flight_frames = 0;
  bool force_kf_supported = true;
  bool pending_force_kf = true;
  uint64_t frame_index = 0;

  // Last observed cursor metadata (preserved on timeout frames)
  int32_t last_pointer_visible = 0;
  int32_t last_pointer_x = 0;
  int32_t last_pointer_y = 0;

  // Reusable MFT output / SW-input samples & pre-allocated ring/slot buffers
  ComPtr<IMFSample> reusable_out_sample;
  ComPtr<IMFMediaBuffer> reusable_out_buf;
  ComPtr<IMFSample> reusable_sw_sample;
  ComPtr<IMFMediaBuffer> reusable_sw_buf;
  uint32_t reusable_sw_bytes = 0;

  struct PendingOutEntry {
    size_t ring_idx = 0;
    uint32_t size = 0;
  };
  std::vector<uint8_t> out_ring[kOutRingSize];
  std::deque<PendingOutEntry> pending_queue;
  size_t out_ring_next = 0;

  std::vector<uint8_t> ffi_out_slot;
  std::vector<uint8_t> cached_vps;
  std::vector<uint8_t> cached_sps;
  std::vector<uint8_t> cached_pps;
  NaluScratch nalu_scratch;

  // Reusable dirty-JPEG scratch vectors
  std::vector<uint8_t> dirty_meta_scratch;
  std::vector<AinetDirtyRect> dirty_raw_scratch;
  std::vector<AinetDirtyRect> dirty_coalesced_scratch;
  std::vector<Box> dirty_box_scratch;
  std::vector<Box> dirty_merged_scratch;
  HANDLE high_res_timer = nullptr;

  ~AinetCaptureSession() {
    releaseEncoder();
    releaseDuplication();
    if (high_res_timer) {
      ::CloseHandle(high_res_timer);
      high_res_timer = nullptr;
    }
    if (mf_started) {
      ::MFShutdown();
      mf_started = false;
    }
  }

  void releaseDuplication() noexcept {
    cursor_in_view.Reset();
    cursor_tex.Reset();
    has_cursor_shape = false;
    vp_in_mirror_view.Reset();
    vp_in_mirror_tex.Reset();
    vp_in_mirror_fmt = DXGI_FORMAT_UNKNOWN;
    nv12_pool.clear();
    vp.Reset();
    vp_enum.Reset();
    video_context.Reset();
    video_device.Reset();
    vp_src_w = 0;
    vp_src_h = 0;
    bgra_staging.Reset();
    nv12_staging.Reset();
    bgra_staging_w = 0;
    bgra_staging_h = 0;
    dupl.Reset();
    d3d_context.Reset();
    d3d_device.Reset();
    has_first_frame = false;
  }

  void releaseEncoder() noexcept {
    if (mft) {
      mft->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
    }
    event_gen.Reset();
    codec_api.Reset();
    mft.Reset();
    if (mft_activate) {
      mft_activate->ShutdownObject();
      mft_activate.Reset();
    }
    reusable_out_sample.Reset();
    reusable_out_buf.Reset();
    reusable_sw_sample.Reset();
    reusable_sw_buf.Reset();
    reusable_sw_bytes = 0;
    dxgi_manager.Reset();
    pending_queue.clear();
    out_ring_next = 0;
    cached_vps.clear();
    cached_sps.clear();
    cached_pps.clear();
    mft_d3d_aware = false;
    mft_is_async = false;
    mft_is_hardware = false;
    need_input_credits = 0;
    in_flight_frames = 0;
    frame_index = 0;
    pending_force_kf = true;
  }

  void enterCooldown(const std::string& reason) {
    setLastError(reason);
    releaseEncoder();
    releaseDuplication();
    next_retry_at =
        std::chrono::steady_clock::now() +
        std::chrono::milliseconds(static_cast<int64_t>(kCooldownSeconds * 1000.0));
  }

  bool initDxgiAndD3d11() {
    std::vector<EnumCandidate> cands;
    HRESULT hr = enumerateAllOutputs(cands);
    if (FAILED(hr) || cands.empty()) {
      setLastError(FAILED(hr) ? formatHr("CreateDXGIFactory1 failed", hr)
                              : "No attached DXGI outputs available");
      return false;
    }

    size_t chosen = 0;
    if (cfg.monitor_index < 0) {
      for (size_t i = 0; i < cands.size(); ++i) {
        if (cands[i].info.is_primary) {
          chosen = i;
          break;
        }
      }
    } else if (static_cast<size_t>(cfg.monitor_index) < cands.size()) {
      chosen = static_cast<size_t>(cfg.monitor_index);
    } else {
      setLastError("Monitor index out of range");
      return false;
    }

    auto& target = cands[chosen];
    monitor_index = target.info.index;
    out_left = target.info.left;
    out_top = target.info.top;
    out_width = target.info.width;
    out_height = target.info.height;
    dxgi_rotation = target.dxgi_rotation;
    adapter_name = target.info.adapter_name;
    device_name = target.info.device_name;

    const int32_t rawW = (cfg.target_width > 0) ? cfg.target_width : out_width;
    const int32_t rawH = (cfg.target_height > 0) ? cfg.target_height : out_height;
    enc_width = std::clamp(rawW & ~1, 160, 4096);
    enc_height = std::clamp(rawH & ~1, 90, 2160);

    static constexpr D3D_FEATURE_LEVEL kLevels[] = {
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
    };
    D3D_FEATURE_LEVEL chosenLevel = D3D_FEATURE_LEVEL_11_0;

    UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
    hr = ::D3D11CreateDevice(
        target.adapter.Get(),
        D3D_DRIVER_TYPE_UNKNOWN,
        nullptr,
        flags,
        kLevels,
        static_cast<UINT>(std::size(kLevels)),
        D3D11_SDK_VERSION,
        d3d_device.ReleaseAndGetAddressOf(),
        &chosenLevel,
        d3d_context.ReleaseAndGetAddressOf());
    if (FAILED(hr)) {
      flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
      hr = ::D3D11CreateDevice(
          target.adapter.Get(),
          D3D_DRIVER_TYPE_UNKNOWN,
          nullptr,
          flags,
          kLevels,
          static_cast<UINT>(std::size(kLevels)),
          D3D11_SDK_VERSION,
          d3d_device.ReleaseAndGetAddressOf(),
          &chosenLevel,
          d3d_context.ReleaseAndGetAddressOf());
    }
    if (FAILED(hr) || !d3d_device || !d3d_context) {
      setLastError(formatHr("D3D11CreateDevice failed", hr));
      return false;
    }

    ComPtr<ID3D10Multithread> mt;
    if (SUCCEEDED(d3d_device.As(&mt)) && mt) {
      mt->SetMultithreadProtected(TRUE);
    }

    // Try DXGI 1.5 IDXGIOutput5::DuplicateOutput1 first
    ComPtr<IDXGIOutput5> out5;
    if (SUCCEEDED(target.output.As(&out5)) && out5) {
      static constexpr DXGI_FORMAT kFormats[] = {
          DXGI_FORMAT_B8G8R8A8_UNORM,
          DXGI_FORMAT_R8G8B8A8_UNORM,
      };
      hr = out5->DuplicateOutput1(
          d3d_device.Get(), 0, static_cast<UINT>(std::size(kFormats)), kFormats, dupl.ReleaseAndGetAddressOf());
    }
    if (!dupl) {
      ComPtr<IDXGIOutput1> out1;
      hr = target.output.As(&out1);
      if (FAILED(hr) || !out1) {
        setLastError(formatHr("QueryInterface IDXGIOutput1 failed", hr));
        return false;
      }
      hr = out1->DuplicateOutput(d3d_device.Get(), dupl.ReleaseAndGetAddressOf());
    }
    if (FAILED(hr) || !dupl) {
      setLastError(formatHr("DuplicateOutput failed", hr));
      return false;
    }

    d3d_device.As(&video_device);
    d3d_context.As(&video_context);
    return true;
  }

  bool ensureVideoProcessor(uint32_t srcW, uint32_t srcH) {
    if (vp && vp_src_w == srcW && vp_src_h == srcH && !nv12_pool.empty()) {
      return true;
    }
    if (!video_device || !video_context) {
      setLastError("ID3D11VideoDevice / ID3D11VideoContext unavailable on current adapter");
      return false;
    }

    vp.Reset();
    vp_enum.Reset();
    cursor_in_view.Reset();
    vp_in_mirror_view.Reset();
    vp_in_mirror_tex.Reset();
    vp_in_mirror_fmt = DXGI_FORMAT_UNKNOWN;
    nv12_pool.clear();

    D3D11_VIDEO_PROCESSOR_CONTENT_DESC cdesc{};
    cdesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    cdesc.InputFrameRate.Numerator = static_cast<UINT>(std::max(1, cfg.fps));
    cdesc.InputFrameRate.Denominator = 1;
    cdesc.InputWidth = srcW;
    cdesc.InputHeight = srcH;
    cdesc.OutputFrameRate.Numerator = static_cast<UINT>(std::max(1, cfg.fps));
    cdesc.OutputFrameRate.Denominator = 1;
    cdesc.OutputWidth = static_cast<UINT>(enc_width);
    cdesc.OutputHeight = static_cast<UINT>(enc_height);
    cdesc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

    HRESULT hr = video_device->CreateVideoProcessorEnumerator(&cdesc, vp_enum.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !vp_enum) {
      setLastError(formatHr("CreateVideoProcessorEnumerator failed", hr));
      return false;
    }

    UINT inFmtSupport = 0;
    UINT outFmtSupport = 0;
    vp_enum->CheckVideoProcessorFormat(DXGI_FORMAT_B8G8R8A8_UNORM, &inFmtSupport);
    vp_enum->CheckVideoProcessorFormat(DXGI_FORMAT_NV12, &outFmtSupport);
    if ((inFmtSupport & D3D11_VIDEO_PROCESSOR_FORMAT_SUPPORT_INPUT) == 0 ||
        (outFmtSupport & D3D11_VIDEO_PROCESSOR_FORMAT_SUPPORT_OUTPUT) == 0) {
      setLastError("VideoProcessor lacks BGRA->NV12 hardware conversion support");
      return false;
    }

    hr = video_device->CreateVideoProcessor(vp_enum.Get(), 0, vp.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !vp) {
      setLastError(formatHr("CreateVideoProcessor failed", hr));
      return false;
    }

    // Configure color space: full-range sRGB/BT.709 input -> studio-range BT.709 NV12 output
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE inCs{};
    inCs.Usage = 0;
    inCs.RGB_Range = 0;       // 0-255 full range
    inCs.YCbCr_Matrix = 1;    // BT.709
    inCs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
    video_context->VideoProcessorSetStreamColorSpace(vp.Get(), 0, &inCs);

    D3D11_VIDEO_PROCESSOR_COLOR_SPACE outCs{};
    outCs.Usage = 0;
    outCs.RGB_Range = 1;      // 16-235 studio range
    outCs.YCbCr_Matrix = 1;   // BT.709
    outCs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
    video_context->VideoProcessorSetOutputColorSpace(vp.Get(), &outCs);

    if (dxgi_rotation != DXGI_MODE_ROTATION_IDENTITY) {
      video_context->VideoProcessorSetStreamRotation(
          vp.Get(), 0, TRUE, toVpRotation(dxgi_rotation));
    }

    // Allocate VRAM NV12 texture pool
    nv12_pool.resize(kNv12PoolSize);
    for (int i = 0; i < kNv12PoolSize; ++i) {
      D3D11_TEXTURE2D_DESC td{};
      td.Width = static_cast<UINT>(enc_width);
      td.Height = static_cast<UINT>(enc_height);
      td.MipLevels = 1;
      td.ArraySize = 1;
      td.Format = DXGI_FORMAT_NV12;
      td.SampleDesc.Count = 1;
      td.Usage = D3D11_USAGE_DEFAULT;
      td.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_VIDEO_ENCODER;
      hr = d3d_device->CreateTexture2D(&td, nullptr, nv12_pool[i].tex.ReleaseAndGetAddressOf());
      if (FAILED(hr)) {
        td.BindFlags = D3D11_BIND_RENDER_TARGET;
        hr = d3d_device->CreateTexture2D(&td, nullptr, nv12_pool[i].tex.ReleaseAndGetAddressOf());
      }
      if (FAILED(hr) || !nv12_pool[i].tex) {
        setLastError(formatHr("CreateTexture2D(NV12) failed", hr));
        nv12_pool.clear();
        return false;
      }

      D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ovDesc{};
      ovDesc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
      ovDesc.Texture2D.MipSlice = 0;
      hr = video_device->CreateVideoProcessorOutputView(
          nv12_pool[i].tex.Get(), vp_enum.Get(), &ovDesc,
          nv12_pool[i].out_view.ReleaseAndGetAddressOf());
      if (FAILED(hr) || !nv12_pool[i].out_view) {
        setLastError(formatHr("CreateVideoProcessorOutputView(NV12) failed", hr));
        nv12_pool.clear();
        return false;
      }
    }

    vp_src_w = srcW;
    vp_src_h = srcH;
    return true;
  }

  void updateCursorShape(const DXGI_OUTDUPL_FRAME_INFO& info) {
    if (info.PointerShapeBufferSize == 0 || !dupl) return;
    pointer_raw_buf.resize(info.PointerShapeBufferSize);
    UINT reqSize = 0;
    DXGI_OUTDUPL_POINTER_SHAPE_INFO shapeInfo{};
    HRESULT hr = dupl->GetFramePointerShape(
        info.PointerShapeBufferSize, pointer_raw_buf.data(), &reqSize, &shapeInfo);
    if (FAILED(hr) || shapeInfo.Width == 0 || shapeInfo.Height == 0) {
      return;
    }

    const uint32_t w = shapeInfo.Width;
    uint32_t h = shapeInfo.Height;
    if (shapeInfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME) {
      h /= 2;
      if (h == 0) return;
    }

    pointer_bgra_buf.assign(static_cast<size_t>(w) * h * 4, 0);
    if (shapeInfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_COLOR) {
      for (uint32_t y = 0; y < h; ++y) {
        const size_t srcOff = static_cast<size_t>(y) * shapeInfo.Pitch;
        const size_t dstOff = static_cast<size_t>(y) * w * 4;
        if (srcOff + w * 4 <= reqSize) {
          std::memcpy(pointer_bgra_buf.data() + dstOff, pointer_raw_buf.data() + srcOff, w * 4);
        }
      }
    } else if (shapeInfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR) {
      for (uint32_t y = 0; y < h; ++y) {
        for (uint32_t x = 0; x < w; ++x) {
          const size_t srcOff = static_cast<size_t>(y) * shapeInfo.Pitch + x * 4;
          const size_t dstOff = (static_cast<size_t>(y) * w + x) * 4;
          if (srcOff + 4 > reqSize) continue;
          const uint8_t b = pointer_raw_buf[srcOff + 0];
          const uint8_t g = pointer_raw_buf[srcOff + 1];
          const uint8_t r = pointer_raw_buf[srcOff + 2];
          const uint8_t a = pointer_raw_buf[srcOff + 3];
          if (a == 0) {
            pointer_bgra_buf[dstOff + 0] = b;
            pointer_bgra_buf[dstOff + 1] = g;
            pointer_bgra_buf[dstOff + 2] = r;
            pointer_bgra_buf[dstOff + 3] = 255;
          } else {
            // XOR mask pixel: render visible contrast highlight without CPU desktop readback
            pointer_bgra_buf[dstOff + 0] = static_cast<uint8_t>(255 - b);
            pointer_bgra_buf[dstOff + 1] = static_cast<uint8_t>(255 - g);
            pointer_bgra_buf[dstOff + 2] = static_cast<uint8_t>(255 - r);
            pointer_bgra_buf[dstOff + 3] = (b | g | r) ? 200 : 0;
          }
        }
      }
    } else if (shapeInfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME) {
      for (uint32_t y = 0; y < h; ++y) {
        for (uint32_t x = 0; x < w; ++x) {
          const uint8_t maskBit = static_cast<uint8_t>(0x80 >> (x & 7));
          const size_t andOff = static_cast<size_t>(y) * shapeInfo.Pitch + (x >> 3);
          const size_t xorOff = static_cast<size_t>(y + h) * shapeInfo.Pitch + (x >> 3);
          if (xorOff >= reqSize) continue;
          const bool andSet = (pointer_raw_buf[andOff] & maskBit) != 0;
          const bool xorSet = (pointer_raw_buf[xorOff] & maskBit) != 0;
          const size_t dstOff = (static_cast<size_t>(y) * w + x) * 4;
          if (!andSet && !xorSet) {
            pointer_bgra_buf[dstOff + 3] = 255;  // Opaque black
          } else if (!andSet && xorSet) {
            pointer_bgra_buf[dstOff + 0] = 255;
            pointer_bgra_buf[dstOff + 1] = 255;
            pointer_bgra_buf[dstOff + 2] = 255;
            pointer_bgra_buf[dstOff + 3] = 255;  // Opaque white
          } else if (andSet && xorSet) {
            pointer_bgra_buf[dstOff + 0] = 255;
            pointer_bgra_buf[dstOff + 1] = 255;
            pointer_bgra_buf[dstOff + 2] = 255;
            pointer_bgra_buf[dstOff + 3] = 210;  // Visible I-beam / inverted cursor
          }
        }
      }
    }

    if (!cursor_tex || cursor_w != w || cursor_h != h) {
      cursor_in_view.Reset();
      cursor_tex.Reset();
      D3D11_TEXTURE2D_DESC cdesc{};
      cdesc.Width = w;
      cdesc.Height = h;
      cdesc.MipLevels = 1;
      cdesc.ArraySize = 1;
      cdesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      cdesc.SampleDesc.Count = 1;
      cdesc.Usage = D3D11_USAGE_DEFAULT;
      cdesc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
      if (FAILED(d3d_device->CreateTexture2D(&cdesc, nullptr, cursor_tex.ReleaseAndGetAddressOf()))) {
        has_cursor_shape = false;
        return;
      }
      if (video_device && vp_enum) {
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivDesc{};
        ivDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        ivDesc.Texture2D.MipSlice = 0;
        video_device->CreateVideoProcessorInputView(
            cursor_tex.Get(), vp_enum.Get(), &ivDesc, cursor_in_view.ReleaseAndGetAddressOf());
      }
      cursor_w = w;
      cursor_h = h;
    }

    d3d_context->UpdateSubresource(
        cursor_tex.Get(), 0, nullptr, pointer_bgra_buf.data(), w * 4, 0);
    cursor_hotspot_x = shapeInfo.HotSpot.x;
    cursor_hotspot_y = shapeInfo.HotSpot.y;
    has_cursor_shape = static_cast<bool>(cursor_tex);
  }

  bool convertFrameInVramToNv12(
      ID3D11Texture2D* desktopTex,
      const DXGI_OUTDUPL_FRAME_INFO& info,
      ID3D11Texture2D** outNv12Tex) {
    D3D11_TEXTURE2D_DESC tdesc{};
    desktopTex->GetDesc(&tdesc);
    if (!ensureVideoProcessor(tdesc.Width, tdesc.Height)) return false;

    if (cfg.composite_cursor) {
      updateCursorShape(info);
      if (has_cursor_shape && cursor_tex && !cursor_in_view) {
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivDesc{};
        ivDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        ivDesc.Texture2D.MipSlice = 0;
        video_device->CreateVideoProcessorInputView(
            cursor_tex.Get(), vp_enum.Get(), &ivDesc, cursor_in_view.ReleaseAndGetAddressOf());
      }
    }

    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivDesc{};
    ivDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    ivDesc.Texture2D.MipSlice = 0;
    ComPtr<ID3D11VideoProcessorInputView> desktopInView;
    HRESULT hr = video_device->CreateVideoProcessorInputView(
        desktopTex, vp_enum.Get(), &ivDesc, desktopInView.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !desktopInView) {
      // Some DXGI surfaces require a VideoProcessor-compatible VRAM mirror texture (still 0 CPU copy)
      if (!vp_in_mirror_tex || vp_in_mirror_fmt != tdesc.Format) {
        vp_in_mirror_view.Reset();
        vp_in_mirror_tex.Reset();
        D3D11_TEXTURE2D_DESC md{};
        md.Width = tdesc.Width;
        md.Height = tdesc.Height;
        md.MipLevels = 1;
        md.ArraySize = 1;
        md.Format = tdesc.Format;
        md.SampleDesc.Count = 1;
        md.Usage = D3D11_USAGE_DEFAULT;
        md.BindFlags = D3D11_BIND_RENDER_TARGET;
        if (SUCCEEDED(d3d_device->CreateTexture2D(&md, nullptr, vp_in_mirror_tex.ReleaseAndGetAddressOf())) &&
            vp_in_mirror_tex) {
          hr = video_device->CreateVideoProcessorInputView(
              vp_in_mirror_tex.Get(), vp_enum.Get(), &ivDesc,
              vp_in_mirror_view.ReleaseAndGetAddressOf());
          vp_in_mirror_fmt = tdesc.Format;
        }
      }
      if (vp_in_mirror_tex && vp_in_mirror_view) {
        d3d_context->CopyResource(vp_in_mirror_tex.Get(), desktopTex);
        desktopInView = vp_in_mirror_view;
        hr = S_OK;
      }
    }
    if (FAILED(hr) || !desktopInView) {
      setLastError(formatHr("CreateVideoProcessorInputView(desktop) failed", hr));
      return false;
    }

    const RECT srcRect{0, 0, static_cast<LONG>(tdesc.Width), static_cast<LONG>(tdesc.Height)};
    const RECT dstRect{0, 0, enc_width, enc_height};
    video_context->VideoProcessorSetStreamSourceRect(vp.Get(), 0, TRUE, &srcRect);
    video_context->VideoProcessorSetStreamDestRect(vp.Get(), 0, TRUE, &dstRect);
    video_context->VideoProcessorSetOutputTargetRect(vp.Get(), TRUE, &dstRect);

    D3D11_VIDEO_PROCESSOR_STREAM streams[2]{};
    streams[0].Enable = TRUE;
    streams[0].pInputSurface = desktopInView.Get();
    UINT streamCount = 1;

    if (cfg.composite_cursor && has_cursor_shape && cursor_in_view &&
        info.PointerPosition.Visible && out_width > 0 && out_height > 0) {
      const int32_t rawX = info.PointerPosition.Position.x - cursor_hotspot_x;
      const int32_t rawY = info.PointerPosition.Position.y - cursor_hotspot_y;
      const double sx = static_cast<double>(enc_width) / static_cast<double>(out_width);
      const double sy = static_cast<double>(enc_height) / static_cast<double>(out_height);
      const int32_t dx = static_cast<int32_t>(std::lround(rawX * sx));
      const int32_t dy = static_cast<int32_t>(std::lround(rawY * sy));
      const int32_t dw = std::max<int32_t>(1, static_cast<int32_t>(std::lround(cursor_w * sx)));
      const int32_t dh = std::max<int32_t>(1, static_cast<int32_t>(std::lround(cursor_h * sy)));

      const RECT cSrc{0, 0, static_cast<LONG>(cursor_w), static_cast<LONG>(cursor_h)};
      const RECT cDst{dx, dy, dx + dw, dy + dh};
      if (cDst.right > 0 && cDst.bottom > 0 && cDst.left < enc_width && cDst.top < enc_height) {
        video_context->VideoProcessorSetStreamSourceRect(vp.Get(), 1, TRUE, &cSrc);
        video_context->VideoProcessorSetStreamDestRect(vp.Get(), 1, TRUE, &cDst);
        video_context->VideoProcessorSetStreamAlpha(vp.Get(), 1, TRUE, 1.0f);
        streams[1].Enable = TRUE;
        streams[1].pInputSurface = cursor_in_view.Get();
        streamCount = 2;
      }
    }

    auto& slot = nv12_pool[nv12_slot_idx % nv12_pool.size()];
    nv12_slot_idx = (nv12_slot_idx + 1) % nv12_pool.size();

    hr = video_context->VideoProcessorBlt(
        vp.Get(), slot.out_view.Get(), static_cast<UINT>(frame_index), streamCount, streams);
    if (FAILED(hr)) {
      setLastError(formatHr("VideoProcessorBlt failed", hr));
      return false;
    }

    *outNv12Tex = slot.tex.Get();
    return true;
  }

  ComPtr<IMFMediaType> createEncodedOutputType() {
    ComPtr<IMFMediaType> mt;
    if (FAILED(::MFCreateMediaType(mt.ReleaseAndGetAddressOf()))) return nullptr;
    const GUID subtype = (cfg.codec == AINET_CODEC_HEVC) ? MFVideoFormat_HEVC : MFVideoFormat_H264;
    mt->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    mt->SetGUID(MF_MT_SUBTYPE, subtype);
    mt->SetUINT32(MF_MT_AVG_BITRATE, static_cast<UINT32>(cfg.bitrate_bps));
    mt->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    mt->SetUINT64(MF_MT_FRAME_SIZE, packU32Pair(enc_width, enc_height));
    mt->SetUINT64(MF_MT_FRAME_RATE, packU32Pair(cfg.fps, 1));
    if (cfg.codec == AINET_CODEC_H264) {
      mt->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_ConstrainedBase);
    } else {
      mt->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH265VProfile_Main_420_8);
    }
    return mt;
  }

  ComPtr<IMFMediaType> createNv12InputType() {
    ComPtr<IMFMediaType> mt;
    if (FAILED(::MFCreateMediaType(mt.ReleaseAndGetAddressOf()))) return nullptr;
    mt->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    mt->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
    mt->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    mt->SetUINT64(MF_MT_FRAME_SIZE, packU32Pair(enc_width, enc_height));
    mt->SetUINT64(MF_MT_FRAME_RATE, packU32Pair(cfg.fps, 1));
    return mt;
  }

  bool tryActivateMftList(UINT32 enumFlags, bool isHw) {
    MFT_REGISTER_TYPE_INFO outInfo{};
    outInfo.guidMajorType = MFMediaType_Video;
    outInfo.guidSubtype = (cfg.codec == AINET_CODEC_HEVC) ? MFVideoFormat_HEVC : MFVideoFormat_H264;

    IMFActivate** rawActivates = nullptr;
    UINT32 count = 0;
    HRESULT hr = ::MFTEnumEx(
        MFT_CATEGORY_VIDEO_ENCODER, enumFlags, nullptr, &outInfo, &rawActivates, &count);
    if (FAILED(hr) || count == 0 || !rawActivates) {
      return false;
    }

    struct RankedActivate {
      IMFActivate* act;
      int priority;
      std::string name;
    };
    std::vector<RankedActivate> ranked;
    ranked.reserve(count);
    for (UINT32 i = 0; i < count; ++i) {
      CoTaskMemGuard<WCHAR> fname;
      UINT32 cch = 0;
      std::string nameUtf8 = isHw ? "Hardware Encoder MFT" : "Software Encoder MFT";
      if (SUCCEEDED(rawActivates[i]->GetAllocatedString(
              MFT_FRIENDLY_NAME_Attribute, fname.Put(), &cch)) &&
          fname.Get()) {
        nameUtf8 = wideToUtf8(fname.Get());
      }
      int prio = 50;
      if (nameUtf8.find("NVIDIA") != std::string::npos || nameUtf8.find("NVENC") != std::string::npos) {
        prio = 0;  // NVENC primary
      } else if (nameUtf8.find("Intel") != std::string::npos || nameUtf8.find("Quick Sync") != std::string::npos) {
        prio = 10;  // Intel QSV fallback
      } else if (nameUtf8.find("AMD") != std::string::npos) {
        prio = 20;
      }
      ranked.push_back({rawActivates[i], prio, std::move(nameUtf8)});
    }
    std::stable_sort(ranked.begin(), ranked.end(), [](const RankedActivate& a, const RankedActivate& b) {
      return a.priority < b.priority;
    });

    bool activated = false;
    for (auto& cand : ranked) {
      ComPtr<IMFTransform> candidateMft;
      if (FAILED(cand.act->ActivateObject(__uuidof(IMFTransform), candidateMft.ReleaseAndGetVoidAddressOf())) ||
          !candidateMft) {
        continue;
      }

      UINT32 isAsync = 0;
      ComPtr<IMFAttributes> attrs;
      if (SUCCEEDED(candidateMft->GetAttributes(attrs.ReleaseAndGetAddressOf())) && attrs) {
        attrs->GetUINT32(MF_TRANSFORM_ASYNC, &isAsync);
        if (isAsync) {
          attrs->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
        }
        // Request strict 1-frame low-latency mode on the MFT itself.
        attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
      }

      bool d3dBound = false;
      if (dxgi_manager) {
        HRESULT hrMgr = candidateMft->ProcessMessage(
            MFT_MESSAGE_SET_D3D_MANAGER, reinterpret_cast<ULONG_PTR>(dxgi_manager.Get()));
        d3dBound = SUCCEEDED(hrMgr);
      }

      ComPtr<ICodecAPI> capi;
      if (SUCCEEDED(candidateMft.As(&capi)) && capi) {
        VariantGuard pv;
        pv.SetBool(true);
        capi->SetValue(&CODECAPI_AVLowLatencyMode, &pv.var);
        pv.SetUInt32(0);
        capi->SetValue(&CODECAPI_AVEncMPVDefaultBPictureCount, &pv.var);
        pv.SetUInt32(eAVEncCommonRateControlMode_CBR);
        capi->SetValue(&CODECAPI_AVEncCommonRateControlMode, &pv.var);
        pv.SetUInt32(static_cast<uint32_t>(cfg.bitrate_bps));
        capi->SetValue(&CODECAPI_AVEncCommonMeanBitRate, &pv.var);
        pv.SetUInt32(static_cast<uint32_t>(cfg.bitrate_bps));
        capi->SetValue(&CODECAPI_AVEncCommonMaxBitRate, &pv.var);
        const uint32_t gop = (cfg.gop_size > 0) ? static_cast<uint32_t>(cfg.gop_size)
                                                : static_cast<uint32_t>(std::max(30, cfg.fps * 2));
        pv.SetUInt32(gop);
        capi->SetValue(&CODECAPI_AVEncMPVGOPSize, &pv.var);
      }

      auto outMt = createEncodedOutputType();
      HRESULT hrOut = outMt ? candidateMft->SetOutputType(0, outMt.Get(), 0) : E_FAIL;
      if (FAILED(hrOut) && cfg.codec == AINET_CODEC_H264 && outMt) {
        outMt->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main);
        hrOut = candidateMft->SetOutputType(0, outMt.Get(), 0);
      }

      auto inMt = createNv12InputType();
      HRESULT hrIn = (SUCCEEDED(hrOut) && inMt) ? candidateMft->SetInputType(0, inMt.Get(), 0) : E_FAIL;

      if (FAILED(hrOut) || FAILED(hrIn)) {
        candidateMft.Reset();
        cand.act->ShutdownObject();
        continue;
      }

      MFT_OUTPUT_STREAM_INFO osi{};
      candidateMft->GetOutputStreamInfo(0, &osi);

      ComPtr<IMFMediaEventGenerator> eg;
      if (isAsync) {
        if (FAILED(candidateMft.As(&eg)) || !eg) {
          candidateMft.Reset();
          cand.act->ShutdownObject();
          continue;
        }
      }

      candidateMft->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
      candidateMft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);

      mft = std::move(candidateMft);
      mft_activate.Attach(cand.act);
      mft_activate->AddRef();
      codec_api = std::move(capi);
      event_gen = std::move(eg);
      mft_d3d_aware = d3dBound;
      mft_is_async = (isAsync != 0);
      mft_is_hardware = isHw;
      mft_provides_samples = (osi.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
      mft_out_buf_size = std::max<uint32_t>(osi.cbSize, 1024 * 1024);
      mft_backend_name = std::move(cand.name);
      need_input_credits = 0;
      in_flight_frames = 0;
      force_kf_supported = true;
      pending_force_kf = true;
      frame_index = 0;
      if (ffi_out_slot.capacity() < kInitialFfiSlotBytes) {
        ffi_out_slot.reserve(kInitialFfiSlotBytes);
      }
      for (auto& slot : out_ring) {
        if (slot.capacity() < 512 * 1024) slot.reserve(512 * 1024);
      }
      if (!mft_provides_samples) {
        ::MFCreateSample(reusable_out_sample.ReleaseAndGetAddressOf());
        ::MFCreateMemoryBuffer(mft_out_buf_size, reusable_out_buf.ReleaseAndGetAddressOf());
        if (reusable_out_sample && reusable_out_buf) {
          reusable_out_sample->AddBuffer(reusable_out_buf.Get());
        }
      }
      activated = true;
      break;
    }

    for (UINT32 i = 0; i < count; ++i) {
      rawActivates[i]->Release();
    }
    ::CoTaskMemFree(rawActivates);
    return activated;
  }

  bool initEncoder() {
    releaseEncoder();
    if (!mf_started) {
      HRESULT hrMf = ::MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
      if (FAILED(hrMf)) {
        setLastError(formatHr("MFStartup failed", hrMf));
        return false;
      }
      mf_started = true;
    }

    if (d3d_device) {
      HRESULT hrMgr = ::MFCreateDXGIDeviceManager(
          &dxgi_reset_token, dxgi_manager.ReleaseAndGetAddressOf());
      if (SUCCEEDED(hrMgr) && dxgi_manager) {
        dxgi_manager->ResetDevice(d3d_device.Get(), dxgi_reset_token);
      }
    }

    if (cfg.prefer_hardware) {
      if (tryActivateMftList(
              MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_ASYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, true)) {
        return true;
      }
    }
    if (tryActivateMftList(MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, false)) {
      return true;
    }
    if (!cfg.prefer_hardware) {
      if (tryActivateMftList(
              MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_ASYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER, true)) {
        return true;
      }
    }

    setLastError("No Media Foundation video encoder MFT available");
    return false;
  }

  bool ensureInitialized() {
    if (dupl && mft) return true;
    if (std::chrono::steady_clock::now() < next_retry_at) {
      return false;
    }
    releaseEncoder();
    releaseDuplication();
    if (!initDxgiAndD3d11()) {
      enterCooldown(ainet::detail::getLastError());
      return false;
    }
    if (!initEncoder()) {
      enterCooldown(ainet::detail::getLastError());
      return false;
    }
    return true;
  }

  bool pullMftOutputToSlot(size_t& outRingIdx, uint32_t& outSize) {
    outSize = 0;
    if (!mft) return false;

    MFT_OUTPUT_DATA_BUFFER odb{};
    if (!mft_provides_samples) {
      if (!reusable_out_sample || !reusable_out_buf) {
        if (FAILED(::MFCreateSample(reusable_out_sample.ReleaseAndGetAddressOf()))) return false;
        if (FAILED(::MFCreateMemoryBuffer(mft_out_buf_size, reusable_out_buf.ReleaseAndGetAddressOf()))) {
          return false;
        }
        reusable_out_sample->AddBuffer(reusable_out_buf.Get());
      } else {
        reusable_out_buf->SetCurrentLength(0);
      }
      odb.pSample = reusable_out_sample.Get();
    }

    DWORD status = 0;
    HRESULT hr = mft->ProcessOutput(0, 1, &odb, &status);
    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
      ComPtr<IMFMediaType> newMt;
      if (SUCCEEDED(mft->GetOutputAvailableType(0, 0, newMt.ReleaseAndGetAddressOf())) && newMt) {
        mft->SetOutputType(0, newMt.Get(), 0);
      }
      if (odb.pEvents) {
        odb.pEvents->Release();
        odb.pEvents = nullptr;
      }
      if (mft_provides_samples && odb.pSample) {
        odb.pSample->Release();
        odb.pSample = nullptr;
      }
      hr = mft->ProcessOutput(0, 1, &odb, &status);
    }

    if (odb.pEvents) {
      odb.pEvents->Release();
      odb.pEvents = nullptr;
    }

    ComPtr<IMFSample> outSample;
    if (mft_provides_samples && odb.pSample) {
      outSample.Attach(odb.pSample);
    } else if (!mft_provides_samples) {
      outSample = reusable_out_sample;
    }

    if (FAILED(hr) || !outSample) {
      return false;
    }

    ComPtr<IMFMediaBuffer> contig;
    if (FAILED(outSample->ConvertToContiguousBuffer(contig.ReleaseAndGetAddressOf())) || !contig) {
      return false;
    }
    BYTE* ptr = nullptr;
    DWORD curLen = 0;
    if (SUCCEEDED(contig->Lock(&ptr, nullptr, &curLen)) && ptr && curLen > 0) {
      while (pending_queue.size() >= kOutRingSize) {
        pending_queue.pop_front();
      }
      const size_t idx = out_ring_next % kOutRingSize;
      out_ring_next = (out_ring_next + 1) % kOutRingSize;
      out_ring[idx].assign(ptr, ptr + curLen);
      contig->Unlock();
      outRingIdx = idx;
      outSize = static_cast<uint32_t>(curLen);
      if (in_flight_frames > 0) --in_flight_frames;
      return true;
    }
    return false;
  }

  void ensureHighResTimer() noexcept {
    if (high_res_timer) return;
#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
    constexpr DWORD kHighResFlag = 0x00000002;
#else
    constexpr DWORD kHighResFlag = CREATE_WAITABLE_TIMER_HIGH_RESOLUTION;
#endif
    high_res_timer = ::CreateWaitableTimerExW(
        nullptr, nullptr, kHighResFlag, TIMER_ALL_ACCESS);
  }

  void drainAsyncEvents(int waitMs, bool stopOnOutput = false) {
    if (!mft_is_async || !event_gen) return;
    const auto deadline =
        (waitMs > 0)
            ? (std::chrono::steady_clock::now() + std::chrono::milliseconds(waitMs))
            : std::chrono::steady_clock::time_point{};
    int spins = 0;
    for (;;) {
      ComPtr<IMFMediaEvent> ev;
      HRESULT hr = event_gen->GetEvent(MF_EVENT_FLAG_NO_WAIT, ev.ReleaseAndGetAddressOf());
      if (SUCCEEDED(hr) && ev) {
        MediaEventType met = MEUnknown;
        ev->GetType(&met);
        if (met == METransformNeedInput) {
          ++need_input_credits;
        } else if (met == METransformHaveOutput) {
          size_t rIdx = 0;
          uint32_t rSize = 0;
          if (pullMftOutputToSlot(rIdx, rSize) && rSize > 0) {
            pending_queue.push_back({rIdx, rSize});
          }
        }
        continue;
      }
      if (hr != MF_E_NO_EVENTS_AVAILABLE) break;
      if (waitMs <= 0) break;
      if (stopOnOutput && !pending_queue.empty()) break;
      if (need_input_credits > 0 && !pending_queue.empty()) break;
      const auto now = std::chrono::steady_clock::now();
      if (now >= deadline) break;
      if (spins < 2) {
        ++spins;
        ::SwitchToThread();
        continue;
      }
      ensureHighResTimer();
      if (high_res_timer) {
        const auto remUs =
            std::chrono::duration_cast<std::chrono::microseconds>(deadline - now).count();
        const int64_t waitUs = std::clamp<int64_t>(remUs, 100, 500);
        LARGE_INTEGER li{};
        li.QuadPart = -(waitUs * 10LL);
        if (::SetWaitableTimerEx(high_res_timer, &li, 0, nullptr, nullptr, nullptr, 0)) {
          ::WaitForSingleObject(high_res_timer, 2);
          continue;
        }
      }
      std::this_thread::sleep_for(std::chrono::microseconds(250));
    }
  }

  ComPtr<IMFSample> wrapNv12TextureAsSample(ID3D11Texture2D* nv12Tex, int64_t pts100ns, int64_t dur100ns) {
    if (mft_d3d_aware) {
      ComPtr<IMFSample> sample;
      if (FAILED(::MFCreateSample(sample.ReleaseAndGetAddressOf()))) return nullptr;
      ComPtr<IMFMediaBuffer> dxgiBuf;
      HRESULT hr = ::MFCreateDXGISurfaceBuffer(
          __uuidof(ID3D11Texture2D), nv12Tex, 0, FALSE, dxgiBuf.ReleaseAndGetAddressOf());
      if (SUCCEEDED(hr) && dxgiBuf) {
        ComPtr<IMF2DBuffer> buf2d;
        DWORD contigLen = static_cast<DWORD>(enc_width * enc_height * 3 / 2);
        if (SUCCEEDED(dxgiBuf.As(&buf2d)) && buf2d) {
          buf2d->GetContiguousLength(&contigLen);
        }
        dxgiBuf->SetCurrentLength(contigLen);
        sample->AddBuffer(dxgiBuf.Get());
        sample->SetSampleTime(pts100ns);
        sample->SetSampleDuration(dur100ns);
        return sample;
      }
    }

    // Fallback for SW MFTs that rejected MFT_MESSAGE_SET_D3D_MANAGER: stage NV12 only
    D3D11_TEXTURE2D_DESC desc{};
    nv12Tex->GetDesc(&desc);
    if (!nv12_staging) {
      D3D11_TEXTURE2D_DESC sd = desc;
      sd.Usage = D3D11_USAGE_STAGING;
      sd.BindFlags = 0;
      sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      sd.MiscFlags = 0;
      if (FAILED(d3d_device->CreateTexture2D(&sd, nullptr, nv12_staging.ReleaseAndGetAddressOf()))) {
        return nullptr;
      }
    }
    d3d_context->CopyResource(nv12_staging.Get(), nv12Tex);
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(d3d_context->Map(nv12_staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) {
      return nullptr;
    }

    const uint32_t w = desc.Width;
    const uint32_t h = desc.Height;
    const uint32_t nv12Bytes = w * h * 3 / 2;
    if (!reusable_sw_sample || !reusable_sw_buf || reusable_sw_bytes != nv12Bytes) {
      reusable_sw_sample.Reset();
      reusable_sw_buf.Reset();
      reusable_sw_bytes = 0;
      if (SUCCEEDED(::MFCreateMemoryBuffer(nv12Bytes, reusable_sw_buf.ReleaseAndGetAddressOf())) &&
          reusable_sw_buf &&
          SUCCEEDED(::MFCreateSample(reusable_sw_sample.ReleaseAndGetAddressOf())) &&
          reusable_sw_sample) {
        reusable_sw_sample->AddBuffer(reusable_sw_buf.Get());
        reusable_sw_bytes = nv12Bytes;
      }
    }
    ComPtr<IMFSample> sample;
    if (reusable_sw_buf && reusable_sw_sample) {
      BYTE* dst = nullptr;
      if (SUCCEEDED(reusable_sw_buf->Lock(&dst, nullptr, nullptr)) && dst) {
        const auto* src = static_cast<const uint8_t*>(mapped.pData);
        if (mapped.RowPitch == w) {
          std::memcpy(dst, src, nv12Bytes);
        } else {
          const uint32_t totalRows = h + h / 2;
          for (uint32_t row = 0; row < totalRows; ++row) {
            std::memcpy(dst + row * w, src + row * mapped.RowPitch, w);
          }
        }
        reusable_sw_buf->Unlock();
        reusable_sw_buf->SetCurrentLength(nv12Bytes);
        sample = reusable_sw_sample;
        sample->SetSampleTime(pts100ns);
        sample->SetSampleDuration(dur100ns);
      }
    }
    d3d_context->Unmap(nv12_staging.Get(), 0);
    return sample;
  }

  void triggerForceKeyframe() {
    if (codec_api && force_kf_supported) {
      VariantGuard pv;
      pv.SetUInt32(1);
      if (SUCCEEDED(codec_api->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &pv.var))) {
        return;
      }
      pv.SetBool(true);
      if (SUCCEEDED(codec_api->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &pv.var))) {
        return;
      }
      force_kf_supported = false;
    }
    if (!mft_is_async && mft) {
      mft->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
      mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    }
  }

  bool ensureBgraStaging(uint32_t w, uint32_t h, DXGI_FORMAT fmt) {
    if (bgra_staging && bgra_staging_w == w && bgra_staging_h == h && bgra_staging_fmt == fmt) {
      return true;
    }
    bgra_staging.Reset();
    D3D11_TEXTURE2D_DESC sd{};
    sd.Width = w;
    sd.Height = h;
    sd.MipLevels = 1;
    sd.ArraySize = 1;
    sd.Format = fmt;
    sd.SampleDesc.Count = 1;
    sd.Usage = D3D11_USAGE_STAGING;
    sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(d3d_device->CreateTexture2D(&sd, nullptr, bgra_staging.ReleaseAndGetAddressOf()))) {
      return false;
    }
    bgra_staging_w = w;
    bgra_staging_h = h;
    bgra_staging_fmt = fmt;
    return true;
  }

  bool ensureWicFactory() {
    if (wic_factory) return true;
    HRESULT hr = ::CoCreateInstance(
        CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
        __uuidof(IWICImagingFactory), wic_factory.ReleaseAndGetVoidAddressOf());
    return SUCCEEDED(hr) && wic_factory;
  }
};

extern "C" {

AINET_API int32_t AINET_CALL ainet_enum_monitors(
    AinetMonitorInfo* out_monitors,
    int32_t max_count,
    int32_t* out_count) {
  ThreadComScope com(COINIT_MULTITHREADED);
  std::vector<EnumCandidate> cands;
  HRESULT hr = enumerateAllOutputs(cands);
  if (FAILED(hr)) {
    setLastError(formatHr("ainet_enum_monitors failed", hr));
    if (out_count) *out_count = 0;
    return AINET_ERR_OS_FAILED;
  }
  if (out_count) {
    *out_count = static_cast<int32_t>(cands.size());
  }
  if (out_monitors && max_count > 0) {
    const size_t n = std::min(cands.size(), static_cast<size_t>(max_count));
    for (size_t i = 0; i < n; ++i) {
      out_monitors[i] = cands[i].info;
    }
  }
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_capture_create(
    const AinetCaptureConfig* config,
    AinetCaptureSession** out_session) {
  if (!out_session) return AINET_ERR_INVALID_ARG;
  *out_session = nullptr;
  ThreadComScope com(COINIT_MULTITHREADED);

  auto* sess = new AinetCaptureSession();
  if (config) {
    sess->cfg = *config;
  } else {
    sess->cfg.monitor_index = -1;
    sess->cfg.fps = kDefaultFps;
    sess->cfg.bitrate_bps = kDefaultBitrateBps;
    sess->cfg.prefer_hardware = 1;
    sess->cfg.composite_cursor = 1;
  }
  sess->cfg.fps = std::clamp(sess->cfg.fps > 0 ? sess->cfg.fps : kDefaultFps, 5, 120);
  sess->cfg.bitrate_bps = std::clamp(
      sess->cfg.bitrate_bps > 0 ? sess->cfg.bitrate_bps : kDefaultBitrateBps,
      250'000, 50'000'000);

  if (!sess->ensureInitialized()) {
    delete sess;
    return AINET_ERR_INIT_FAILED;
  }
  *out_session = sess;
  return AINET_OK;
}

AINET_API void AINET_CALL ainet_capture_destroy(AinetCaptureSession* session) {
  if (!session) return;
  ThreadComScope com(COINIT_MULTITHREADED);
  delete session;
}

AINET_API int32_t AINET_CALL ainet_capture_reconfigure(
    AinetCaptureSession* session,
    const AinetCaptureConfig* config) {
  if (!session || !config) return AINET_ERR_INVALID_ARG;
  ThreadComScope com(COINIT_MULTITHREADED);
  std::lock_guard<std::mutex> lk(session->mu);

  AinetCaptureConfig next = *config;
  next.fps = std::clamp(next.fps > 0 ? next.fps : kDefaultFps, 5, 120);
  next.bitrate_bps = std::clamp(
      next.bitrate_bps > 0 ? next.bitrate_bps : kDefaultBitrateBps,
      250'000, 50'000'000);

  const AinetCaptureConfig prev = session->cfg;
  const bool sameDevice = session->d3d_device && session->dupl &&
      prev.monitor_index == next.monitor_index &&
      prev.prefer_hardware == next.prefer_hardware;

  session->cfg = next;
  session->next_retry_at = {};

  if (sameDevice) {
    const int32_t rawW = (next.target_width > 0) ? next.target_width : session->out_width;
    const int32_t rawH = (next.target_height > 0) ? next.target_height : session->out_height;
    const int32_t newEncW = std::clamp(rawW & ~1, 160, 4096);
    const int32_t newEncH = std::clamp(rawH & ~1, 90, 2160);
    const bool sizeChanged = (newEncW != session->enc_width || newEncH != session->enc_height);
    const bool encoderRebuildNeeded = sizeChanged || !session->mft ||
        prev.codec != next.codec || prev.fps != next.fps || prev.gop_size != next.gop_size;

    if (!encoderRebuildNeeded) {
      if (prev.bitrate_bps != next.bitrate_bps && session->codec_api) {
        VariantGuard pv;
        pv.SetUInt32(static_cast<uint32_t>(next.bitrate_bps));
        session->codec_api->SetValue(&CODECAPI_AVEncCommonMeanBitRate, &pv.var);
        session->codec_api->SetValue(&CODECAPI_AVEncCommonMaxBitRate, &pv.var);
      }
      return AINET_OK;
    }

    session->releaseEncoder();
    if (sizeChanged) {
      session->enc_width = newEncW;
      session->enc_height = newEncH;
      session->vp.Reset();
      session->vp_enum.Reset();
      session->cursor_in_view.Reset();
      session->vp_in_mirror_view.Reset();
      session->vp_in_mirror_tex.Reset();
      session->vp_in_mirror_fmt = DXGI_FORMAT_UNKNOWN;
      session->nv12_pool.clear();
      session->nv12_staging.Reset();
      session->vp_src_w = 0;
      session->vp_src_h = 0;
    }
    if (session->initEncoder()) {
      return AINET_OK;
    }
    // Fall back to full re-init if encoder swap failed
  }

  session->releaseEncoder();
  session->releaseDuplication();
  return session->ensureInitialized() ? AINET_OK : AINET_ERR_INIT_FAILED;
}

AINET_API int32_t AINET_CALL ainet_capture_set_bitrate(
    AinetCaptureSession* session,
    int32_t bitrate_bps) {
  if (!session) return AINET_ERR_INVALID_ARG;
  ThreadComScope com(COINIT_MULTITHREADED);
  std::lock_guard<std::mutex> lk(session->mu);
  const int32_t clamped = std::clamp(bitrate_bps, 250'000, 50'000'000);
  if (session->cfg.bitrate_bps == clamped && session->codec_api) {
    return AINET_OK;
  }
  session->cfg.bitrate_bps = clamped;
  if (!session->codec_api) return AINET_ERR_NOT_SUPPORTED;
  VariantGuard pv;
  pv.SetUInt32(static_cast<uint32_t>(clamped));
  HRESULT hr = session->codec_api->SetValue(&CODECAPI_AVEncCommonMeanBitRate, &pv.var);
  session->codec_api->SetValue(&CODECAPI_AVEncCommonMaxBitRate, &pv.var);
  return SUCCEEDED(hr) ? AINET_OK : AINET_ERR_OS_FAILED;
}

AINET_API int32_t AINET_CALL ainet_capture_request_keyframe(AinetCaptureSession* session) {
  if (!session) return AINET_ERR_INVALID_ARG;
  std::lock_guard<std::mutex> lk(session->mu);
  session->pending_force_kf = true;
  return AINET_OK;
}

namespace {

void fillEncodedPacketInfo(
    AinetCaptureSession* session,
    uint32_t bytesWritten,
    bool isKf,
    AinetEncodedPacketInfo* outInfo) {
  if (!outInfo) return;
  outInfo->bytes_written = bytesWritten;
  outInfo->width = static_cast<uint32_t>(session->enc_width);
  outInfo->height = static_cast<uint32_t>(session->enc_height);
  outInfo->is_keyframe = isKf ? 1 : 0;
  outInfo->codec = session->cfg.codec;
  outInfo->is_hardware = session->mft_is_hardware ? 1 : 0;
  outInfo->pointer_visible = session->last_pointer_visible;
  outInfo->pointer_x = session->last_pointer_x;
  outInfo->pointer_y = session->last_pointer_y;
  outInfo->timestamp_us = steadyNowUs();
  copyTruncatedUtf8(
      outInfo->backend_name, sizeof(outInfo->backend_name), session->mft_backend_name);
}

int32_t emitPendingOne(
    AinetCaptureSession* session,
    uint8_t* directOutBuf,
    uint32_t directOutCap,
    AinetEncodedPacketInfo* outInfo) {
  while (!session->pending_queue.empty()) {
    const auto front = session->pending_queue.front();
    const auto& raw = session->out_ring[front.ring_idx];
    const size_t rawLen = std::min<size_t>(front.size, raw.size());
    bool isKf = false;
    bool hasSlice = false;

    if (directOutBuf != nullptr) {
      uint32_t written = 0;
      const int32_t st = normalizeAccessUnitDirect(
          session->cfg.codec, raw.data(), rawLen,
          session->cached_vps, session->cached_sps, session->cached_pps,
          session->nalu_scratch, directOutBuf, directOutCap, written, isKf, &hasSlice);
      if (st == AINET_ERR_BUFFER_TOO_SMALL) {
        if (outInfo) fillEncodedPacketInfo(session, written, isKf, outInfo);
        return AINET_ERR_BUFFER_TOO_SMALL;
      }
      session->pending_queue.pop_front();
      if (st == AINET_OK && written > 0) {
        if (!hasSlice && !session->pending_queue.empty()) {
          continue;  // Parameter-set-only sample cached; emit next slice AU
        }
        fillEncodedPacketInfo(session, written, isKf, outInfo);
        return AINET_OK;
      }
    } else {
      session->pending_queue.pop_front();
      if (normalizeAccessUnit(
              session->cfg.codec, raw.data(), rawLen,
              session->cached_vps, session->cached_sps, session->cached_pps,
              session->nalu_scratch, session->ffi_out_slot, isKf, &hasSlice) &&
          !session->ffi_out_slot.empty()) {
        if (!hasSlice && !session->pending_queue.empty()) {
          continue;
        }
        fillEncodedPacketInfo(
            session, static_cast<uint32_t>(session->ffi_out_slot.size()), isKf, outInfo);
        return AINET_OK;
      }
    }
  }
  return AINET_STATUS_NEED_MORE;
}

int32_t captureEncodeInternal(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    uint8_t* directOutBuf,
    uint32_t directOutCap,
    AinetEncodedPacketInfo* outInfo) {
  if (outInfo) std::memset(outInfo, 0, sizeof(*outInfo));

  if (!session->ensureInitialized()) {
    return AINET_ERR_INIT_FAILED;
  }

  // Drain any completed async output first before acquiring a new desktop frame
  // to maintain strict 1-in-flight low-latency queuing with zero stale buffering.
  if (session->mft_is_async) {
    session->drainAsyncEvents(0, true);
  }
  if (!session->pending_queue.empty()) {
    const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
    if (st != AINET_STATUS_NEED_MORE) return st;
  }
  if (session->mft_is_async && session->in_flight_frames >= 1) {
    session->drainAsyncEvents(std::clamp(timeout_ms, 1, 16), true);
    if (!session->pending_queue.empty()) {
      const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
      if (st != AINET_STATUS_NEED_MORE) return st;
    }
    if (session->in_flight_frames >= 2) {
      return AINET_STATUS_NEED_MORE;
    }
  }

  DXGI_OUTDUPL_FRAME_INFO finfo{};
  ComPtr<IDXGIResource> res;
  HRESULT hr = session->dupl->AcquireNextFrame(
      static_cast<UINT>(std::max<int32_t>(0, timeout_ms)), &finfo, res.ReleaseAndGetAddressOf());

  if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
    if (session->mft_is_async) {
      session->drainAsyncEvents(0, true);
      if (!session->pending_queue.empty()) {
        const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
        if (st != AINET_STATUS_NEED_MORE) return st;
      }
    }
    return AINET_STATUS_TIMEOUT;
  }

  if (FAILED(hr) || !res) {
    if (hr == DXGI_ERROR_ACCESS_LOST || hr == DXGI_ERROR_DEVICE_REMOVED ||
        hr == DXGI_ERROR_SESSION_DISCONNECTED || hr == E_ACCESSDENIED) {
      session->enterCooldown(formatHr("AcquireNextFrame access lost", hr));
      return AINET_ERR_ACCESS_LOST;
    }
    session->enterCooldown(formatHr("AcquireNextFrame failed", hr));
    return AINET_ERR_OS_FAILED;
  }

  ID3D11Texture2D* nv12Tex = nullptr;
  {
    struct FrameReleaser {
      IDXGIOutputDuplication* d = nullptr;
      ~FrameReleaser() {
        if (d) d->ReleaseFrame();
      }
    } rel{session->dupl.Get()};

    if (!session->has_first_frame && finfo.LastPresentTime.QuadPart == 0 && finfo.AccumulatedFrames == 0) {
      return AINET_STATUS_TIMEOUT;
    }

    ComPtr<ID3D11Texture2D> desktopTex;
    hr = res.As(&desktopTex);
    if (FAILED(hr) || !desktopTex) {
      session->enterCooldown(formatHr("QI ID3D11Texture2D failed", hr));
      return AINET_ERR_OS_FAILED;
    }

    if (!session->convertFrameInVramToNv12(desktopTex.Get(), finfo, &nv12Tex) || !nv12Tex) {
      return AINET_ERR_ENCODE_FAILED;
    }
    session->has_first_frame = true;
    session->last_pointer_visible = finfo.PointerPosition.Visible ? 1 : 0;
    session->last_pointer_x = finfo.PointerPosition.Position.x;
    session->last_pointer_y = finfo.PointerPosition.Position.y;
    // Release DXGI desktop surface immediately after VideoProcessorBlt into our NV12 pool.
  }

  const int64_t dur100ns = std::max<int64_t>(1, 10'000'000LL / session->cfg.fps);
  const int64_t pts100ns = static_cast<int64_t>(session->frame_index) * dur100ns;
  ComPtr<IMFSample> sample = session->wrapNv12TextureAsSample(nv12Tex, pts100ns, dur100ns);
  if (!sample) {
    setLastError("Failed to wrap NV12 VRAM surface into IMFSample");
    return AINET_ERR_ENCODE_FAILED;
  }

  if (session->mft_is_async) {
    if (session->need_input_credits <= 0) {
      session->drainAsyncEvents(15, true);
      if (!session->pending_queue.empty()) {
        const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
        if (st != AINET_STATUS_NEED_MORE) return st;
      }
      if (session->need_input_credits <= 0) {
        session->drainAsyncEvents(30, true);
      }
    }
    if (session->need_input_credits <= 0) {
      if (!session->pending_queue.empty()) {
        const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
        if (st != AINET_STATUS_NEED_MORE) return st;
      }
      return AINET_STATUS_NEED_MORE;
    }
  }

  if (session->pending_force_kf || session->frame_index == 0) {
    session->pending_force_kf = false;
    session->triggerForceKeyframe();
  }

  hr = session->mft->ProcessInput(0, sample.Get(), 0);
  if (FAILED(hr)) {
    setLastError(formatHr("IMFTransform::ProcessInput failed", hr));
    return AINET_ERR_ENCODE_FAILED;
  }
  ++session->frame_index;
  ++session->in_flight_frames;
  if (session->mft_is_async) {
    session->need_input_credits = std::max<int32_t>(0, session->need_input_credits - 1);
    session->drainAsyncEvents(std::clamp(timeout_ms > 0 ? timeout_ms : 40, 12, 60), true);
  } else {
    size_t rIdx = 0;
    uint32_t rSize = 0;
    if (session->pullMftOutputToSlot(rIdx, rSize) && rSize > 0) {
      session->pending_queue.push_back({rIdx, rSize});
    }
  }

  return emitPendingOne(session, directOutBuf, directOutCap, outInfo);
}

}  // namespace

AINET_API int32_t AINET_CALL ainet_capture_encode_next(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    uint8_t* out_buf,
    uint32_t out_buf_capacity,
    AinetEncodedPacketInfo* out_info) {
  if (!session || !out_buf || out_buf_capacity == 0) return AINET_ERR_INVALID_ARG;
  ThreadComScope com(COINIT_MULTITHREADED);
  std::lock_guard<std::mutex> lk(session->mu);
  return captureEncodeInternal(session, timeout_ms, out_buf, out_buf_capacity, out_info);
}

AINET_API int32_t AINET_CALL ainet_capture_encode_next_cb(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    AinetEncodedFrameCallback callback,
    void* user_data) {
  if (!session || !callback) return AINET_ERR_INVALID_ARG;
  ThreadComScope com(COINIT_MULTITHREADED);
  std::lock_guard<std::mutex> lk(session->mu);

  AinetEncodedPacketInfo info{};
  const int32_t st = captureEncodeInternal(session, timeout_ms, nullptr, 0, &info);
  if (st == AINET_OK && !session->ffi_out_slot.empty()) {
    callback(
        session->ffi_out_slot.data(),
        static_cast<uint32_t>(session->ffi_out_slot.size()),
        &info,
        user_data);
  }
  return st;
}

AINET_API int32_t AINET_CALL ainet_capture_dirty_jpeg(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    int32_t jpeg_quality,
    uint8_t* out_jpeg_buf,
    uint32_t out_jpeg_capacity,
    AinetDirtyRect* out_dirty_rects,
    int32_t max_dirty_rects,
    AinetDirtyJpegInfo* out_info) {
  if (!session || !out_jpeg_buf || out_jpeg_capacity == 0) return AINET_ERR_INVALID_ARG;
  ThreadComScope com(COINIT_MULTITHREADED);
  std::lock_guard<std::mutex> lk(session->mu);

  if (out_info) std::memset(out_info, 0, sizeof(*out_info));
  if (!session->ensureInitialized() || !session->ensureWicFactory()) {
    return AINET_ERR_INIT_FAILED;
  }

  DXGI_OUTDUPL_FRAME_INFO finfo{};
  ComPtr<IDXGIResource> res;
  HRESULT hr = session->dupl->AcquireNextFrame(
      static_cast<UINT>(std::max<int32_t>(0, timeout_ms)), &finfo, res.ReleaseAndGetAddressOf());
  if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
    return AINET_STATUS_TIMEOUT;
  }
  if (FAILED(hr) || !res) {
    if (hr == DXGI_ERROR_ACCESS_LOST || hr == DXGI_ERROR_DEVICE_REMOVED) {
      session->enterCooldown(formatHr("AcquireNextFrame access lost", hr));
      return AINET_ERR_ACCESS_LOST;
    }
    session->enterCooldown(formatHr("AcquireNextFrame failed", hr));
    return AINET_ERR_OS_FAILED;
  }

  struct FrameReleaser {
    IDXGIOutputDuplication* d = nullptr;
    void releaseNow() noexcept {
      if (d) {
        d->ReleaseFrame();
        d = nullptr;
      }
    }
    ~FrameReleaser() {
      releaseNow();
    }
  } rel{session->dupl.Get()};

  ComPtr<ID3D11Texture2D> desktopTex;
  if (FAILED(res.As(&desktopTex)) || !desktopTex) return AINET_ERR_OS_FAILED;

  D3D11_TEXTURE2D_DESC tdesc{};
  desktopTex->GetDesc(&tdesc);
  if (tdesc.Format != DXGI_FORMAT_B8G8R8A8_UNORM && tdesc.Format != DXGI_FORMAT_R8G8B8A8_UNORM) {
    return AINET_ERR_NOT_SUPPORTED;
  }

  const int32_t w = static_cast<int32_t>(tdesc.Width);
  const int32_t h = static_cast<int32_t>(tdesc.Height);
  auto& coalesced = session->dirty_coalesced_scratch;
  coalesced.clear();
  bool isFullFrame = !session->has_first_frame;

  if (session->has_first_frame && finfo.TotalMetadataBufferSize > 0) {
    auto& rawRects = session->dirty_raw_scratch;
    rawRects.clear();
    if (session->dirty_meta_scratch.size() < finfo.TotalMetadataBufferSize) {
      session->dirty_meta_scratch.resize(finfo.TotalMetadataBufferSize);
    }
    auto* metaPtr = session->dirty_meta_scratch.data();
    UINT req = 0;
    if (SUCCEEDED(session->dupl->GetFrameMoveRects(
            finfo.TotalMetadataBufferSize, reinterpret_cast<DXGI_OUTDUPL_MOVE_RECT*>(metaPtr), &req))) {
      const size_t nMoves = req / sizeof(DXGI_OUTDUPL_MOVE_RECT);
      const auto* moves = reinterpret_cast<const DXGI_OUTDUPL_MOVE_RECT*>(metaPtr);
      for (size_t i = 0; i < nMoves; ++i) {
        const int32_t rw = moves[i].DestinationRect.right - moves[i].DestinationRect.left;
        const int32_t rh = moves[i].DestinationRect.bottom - moves[i].DestinationRect.top;
        if (rw > 0 && rh > 0) {
          rawRects.push_back({moves[i].DestinationRect.left, moves[i].DestinationRect.top, rw, rh});
          rawRects.push_back({moves[i].SourcePoint.x, moves[i].SourcePoint.y, rw, rh});
        }
      }
    }
    if (SUCCEEDED(session->dupl->GetFrameDirtyRects(
            finfo.TotalMetadataBufferSize, reinterpret_cast<RECT*>(metaPtr), &req))) {
      const size_t nDirty = req / sizeof(RECT);
      const auto* rects = reinterpret_cast<const RECT*>(metaPtr);
      for (size_t i = 0; i < nDirty; ++i) {
        const int32_t rw = rects[i].right - rects[i].left;
        const int32_t rh = rects[i].bottom - rects[i].top;
        if (rw > 0 && rh > 0) {
          rawRects.push_back({rects[i].left, rects[i].top, rw, rh});
        }
      }
    }
    coalesceDirtyRectsScratch(
        rawRects, w, h, session->dirty_box_scratch, session->dirty_merged_scratch,
        coalesced, 16, 2, 32, 0.55, &isFullFrame);
    if (!isFullFrame && coalesced.empty()) {
      return AINET_STATUS_TIMEOUT;
    }
  } else if (session->has_first_frame && finfo.LastPresentTime.QuadPart == 0 && finfo.AccumulatedFrames == 0) {
    return AINET_STATUS_TIMEOUT;
  }

  if (!session->ensureBgraStaging(tdesc.Width, tdesc.Height, tdesc.Format)) {
    return AINET_ERR_OS_FAILED;
  }

  int32_t cropX = 0, cropY = 0, cropW = w, cropH = h;
  if (!isFullFrame && !coalesced.empty()) {
    int32_t x0 = w, y0 = h, x1 = 0, y1 = 0;
    for (const auto& r : coalesced) {
      x0 = std::min(x0, r.x);
      y0 = std::min(y0, r.y);
      x1 = std::max(x1, r.x + r.width);
      y1 = std::max(y1, r.height + r.y);
    }
    cropX = x0;
    cropY = y0;
    cropW = std::max<int32_t>(1, x1 - x0);
    cropH = std::max<int32_t>(1, y1 - y0);
    D3D11_BOX box{
        static_cast<UINT>(cropX), static_cast<UINT>(cropY), 0,
        static_cast<UINT>(cropX + cropW), static_cast<UINT>(cropY + cropH), 1};
    session->d3d_context->CopySubresourceRegion(
        session->bgra_staging.Get(), 0, 0, 0, 0,
        desktopTex.Get(), 0, &box);
  } else {
    isFullFrame = true;
    session->d3d_context->CopyResource(session->bgra_staging.Get(), desktopTex.Get());
  }
  desktopTex.Reset();
  res.Reset();
  // Release DXGI desktop surface before CPU Map + WIC JPEG compression so DWM never stalls.
  rel.releaseNow();

  D3D11_MAPPED_SUBRESOURCE mapped{};
  if (FAILED(session->d3d_context->Map(session->bgra_staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) {
    return AINET_ERR_OS_FAILED;
  }

  const int32_t quality = jpeg_quality > 0 ? jpeg_quality : 85;
  uint32_t jpegLen = 0;
  if (tdesc.Format == DXGI_FORMAT_B8G8R8A8_UNORM) {
    session->has_first_frame = true;
    hr = encodeBgraToJpeg(
        session->wic_factory.Get(),
        static_cast<const uint8_t*>(mapped.pData),
        static_cast<uint32_t>(cropW),
        static_cast<uint32_t>(cropH),
        mapped.RowPitch,
        quality,
        out_jpeg_buf,
        out_jpeg_capacity,
        &jpegLen);
    session->d3d_context->Unmap(session->bgra_staging.Get(), 0);
  } else {
    const uint32_t rowBytes = static_cast<uint32_t>(cropW) * 4;
    session->temp_bgra_buf.resize(static_cast<size_t>(rowBytes) * cropH);
    const auto* base = static_cast<const uint8_t*>(mapped.pData);
    for (int32_t row = 0; row < cropH; ++row) {
      const uint8_t* srcRow = base + static_cast<size_t>(row) * mapped.RowPitch;
      uint8_t* dstRow = session->temp_bgra_buf.data() + static_cast<size_t>(row) * rowBytes;
      std::memcpy(dstRow, srcRow, rowBytes);
      for (uint32_t px = 0; px < rowBytes; px += 4) {
        std::swap(dstRow[px], dstRow[px + 2]);
      }
    }
    session->d3d_context->Unmap(session->bgra_staging.Get(), 0);
    session->has_first_frame = true;

    hr = encodeBgraToJpeg(
        session->wic_factory.Get(),
        session->temp_bgra_buf.data(),
        static_cast<uint32_t>(cropW),
        static_cast<uint32_t>(cropH),
        rowBytes,
        quality,
        out_jpeg_buf,
        out_jpeg_capacity,
        &jpegLen);
  }
  if (hr == HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER)) {
    if (out_info) out_info->jpeg_bytes_written = jpegLen;
    return AINET_ERR_BUFFER_TOO_SMALL;
  }
  if (FAILED(hr)) {
    setLastError(formatHr("WIC JPEG encode failed", hr));
    return AINET_ERR_ENCODE_FAILED;
  }

  if (out_dirty_rects && max_dirty_rects > 0 && !isFullFrame) {
    out_dirty_rects[0] = {cropX, cropY, cropW, cropH};
  }
  if (out_info) {
    out_info->jpeg_bytes_written = jpegLen;
    out_info->frame_width = tdesc.Width;
    out_info->frame_height = tdesc.Height;
    out_info->dirty_rect_count = isFullFrame ? -1 : 1;
    out_info->is_full_frame = isFullFrame ? 1 : 0;
    out_info->pointer_visible = finfo.PointerPosition.Visible ? 1 : 0;
    out_info->pointer_x = finfo.PointerPosition.Position.x;
    out_info->pointer_y = finfo.PointerPosition.Position.y;
    out_info->timestamp_us = steadyNowUs();
  }
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_capture_grab_thumbnail_bgra(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    uint8_t* out_bgra,
    uint32_t out_capacity,
    uint32_t* out_width,
    uint32_t* out_height,
    uint32_t* out_stride) {
  if (!session || !out_bgra || out_capacity == 0) return AINET_ERR_INVALID_ARG;
  ThreadComScope com(COINIT_MULTITHREADED);
  std::lock_guard<std::mutex> lk(session->mu);
  if (!session->ensureInitialized()) return AINET_ERR_INIT_FAILED;

  DXGI_OUTDUPL_FRAME_INFO finfo{};
  ComPtr<IDXGIResource> res;
  HRESULT hr = session->dupl->AcquireNextFrame(
      static_cast<UINT>(std::max<int32_t>(0, timeout_ms)), &finfo, res.ReleaseAndGetAddressOf());
  if (hr == DXGI_ERROR_WAIT_TIMEOUT) return AINET_STATUS_TIMEOUT;
  if (FAILED(hr) || !res) return AINET_ERR_ACCESS_LOST;

  struct FrameReleaser {
    IDXGIOutputDuplication* d = nullptr;
    void releaseNow() noexcept {
      if (d) {
        d->ReleaseFrame();
        d = nullptr;
      }
    }
    ~FrameReleaser() {
      releaseNow();
    }
  } rel{session->dupl.Get()};

  ComPtr<ID3D11Texture2D> tex;
  if (FAILED(res.As(&tex)) || !tex) return AINET_ERR_OS_FAILED;

  D3D11_TEXTURE2D_DESC tdesc{};
  tex->GetDesc(&tdesc);
  const uint32_t rowBytes = tdesc.Width * 4;
  const uint32_t needed = rowBytes * tdesc.Height;
  if (out_width) *out_width = tdesc.Width;
  if (out_height) *out_height = tdesc.Height;
  if (out_stride) *out_stride = rowBytes;
  if (needed > out_capacity) return AINET_ERR_BUFFER_TOO_SMALL;

  if (!session->ensureBgraStaging(tdesc.Width, tdesc.Height, tdesc.Format)) {
    return AINET_ERR_OS_FAILED;
  }
  session->d3d_context->CopyResource(session->bgra_staging.Get(), tex.Get());
  D3D11_MAPPED_SUBRESOURCE mapped{};
  if (FAILED(session->d3d_context->Map(session->bgra_staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) {
    return AINET_ERR_OS_FAILED;
  }
  const auto* src = static_cast<const uint8_t*>(mapped.pData);
  for (uint32_t y = 0; y < tdesc.Height; ++y) {
    std::memcpy(out_bgra + static_cast<size_t>(y) * rowBytes,
                src + static_cast<size_t>(y) * mapped.RowPitch, rowBytes);
  }
  session->d3d_context->Unmap(session->bgra_staging.Get(), 0);
  session->has_first_frame = true;
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_probe_hw_encoder(
    int32_t codec,
    int32_t width,
    int32_t height,
    int32_t prefer_hardware,
    char* out_backend_name,
    int32_t backend_name_cap,
    int32_t* out_is_hardware,
    uint32_t* out_encoded_bytes) {
  ThreadComScope com(COINIT_MULTITHREADED);
  if (out_backend_name && backend_name_cap > 0) out_backend_name[0] = '\0';
  if (out_is_hardware) *out_is_hardware = 0;
  if (out_encoded_bytes) *out_encoded_bytes = 0;

  AinetCaptureSession sess;
  sess.cfg.monitor_index = 0;
  sess.cfg.target_width = (width > 0) ? (width & ~1) : 1280;
  sess.cfg.target_height = (height > 0) ? (height & ~1) : 720;
  sess.cfg.fps = 30;
  sess.cfg.bitrate_bps = 4'000'000;
  sess.cfg.codec = codec;
  sess.cfg.prefer_hardware = prefer_hardware;
  sess.cfg.composite_cursor = 1;
  sess.enc_width = std::clamp(sess.cfg.target_width, 160, 4096);
  sess.enc_height = std::clamp(sess.cfg.target_height, 90, 2160);
  sess.out_width = sess.enc_width;
  sess.out_height = sess.enc_height;

  std::vector<EnumCandidate> cands;
  ComPtr<IDXGIAdapter1> adapter;
  if (SUCCEEDED(enumerateAllOutputs(cands)) && !cands.empty()) {
    adapter = cands[0].adapter;
  }

  static constexpr D3D_FEATURE_LEVEL kLevels[] = {
      D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1};
  D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
  HRESULT hr = ::D3D11CreateDevice(
      adapter.Get(), adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE,
      nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
      kLevels, static_cast<UINT>(std::size(kLevels)), D3D11_SDK_VERSION,
      sess.d3d_device.ReleaseAndGetAddressOf(), &fl, sess.d3d_context.ReleaseAndGetAddressOf());
  if (FAILED(hr)) {
    hr = ::D3D11CreateDevice(
        adapter.Get(), adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE,
        nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        kLevels, static_cast<UINT>(std::size(kLevels)), D3D11_SDK_VERSION,
        sess.d3d_device.ReleaseAndGetAddressOf(), &fl, sess.d3d_context.ReleaseAndGetAddressOf());
  }
  if (FAILED(hr) || !sess.d3d_device || !sess.d3d_context) {
    setLastError(formatHr("Probe D3D11CreateDevice failed", hr));
    return AINET_ERR_INIT_FAILED;
  }

  ComPtr<ID3D10Multithread> mt;
  if (SUCCEEDED(sess.d3d_device.As(&mt)) && mt) mt->SetMultithreadProtected(TRUE);
  sess.d3d_device.As(&sess.video_device);
  sess.d3d_context.As(&sess.video_context);

  if (!sess.initEncoder()) {
    return AINET_ERR_NOT_SUPPORTED;
  }
  if (out_backend_name && backend_name_cap > 0) {
    copyTruncatedUtf8(out_backend_name, static_cast<size_t>(backend_name_cap), sess.mft_backend_name);
  }
  if (out_is_hardware) *out_is_hardware = sess.mft_is_hardware ? 1 : 0;

  // Create synthetic BGRA texture in VRAM and convert BGRA->NV12 via VideoProcessor
  D3D11_TEXTURE2D_DESC td{};
  td.Width = static_cast<UINT>(sess.enc_width);
  td.Height = static_cast<UINT>(sess.enc_height);
  td.MipLevels = 1;
  td.ArraySize = 1;
  td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
  td.SampleDesc.Count = 1;
  td.Usage = D3D11_USAGE_DEFAULT;
  td.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;

  std::vector<uint8_t> initPixels(static_cast<size_t>(sess.enc_width) * sess.enc_height * 4, 0x40);
  D3D11_SUBRESOURCE_DATA initData{initPixels.data(), static_cast<UINT>(sess.enc_width * 4), 0};
  ComPtr<ID3D11Texture2D> bgraTex;
  hr = sess.d3d_device->CreateTexture2D(&td, &initData, bgraTex.ReleaseAndGetAddressOf());
  if (FAILED(hr) || !bgraTex) {
    setLastError(formatHr("Probe CreateTexture2D(BGRA) failed", hr));
    return AINET_ERR_OS_FAILED;
  }

  DXGI_OUTDUPL_FRAME_INFO finfo{};
  for (int f = 0; f < 6; ++f) {
    ID3D11Texture2D* nv12Tex = nullptr;
    if (!sess.convertFrameInVramToNv12(bgraTex.Get(), finfo, &nv12Tex) || !nv12Tex) {
      return AINET_ERR_ENCODE_FAILED;
    }
    const int64_t dur = 333'333;
    const int64_t pts = static_cast<int64_t>(f) * dur;
    ComPtr<IMFSample> sample = sess.wrapNv12TextureAsSample(nv12Tex, pts, dur);
    if (!sample) {
      setLastError("Probe wrapNv12TextureAsSample failed");
      return AINET_ERR_ENCODE_FAILED;
    }

    if (sess.mft_is_async) {
      sess.drainAsyncEvents(40, true);
      if (sess.need_input_credits <= 0 && sess.pending_queue.empty()) {
        continue;
      }
    }
    if (f == 0) sess.triggerForceKeyframe();
    if (sess.mft_is_async && sess.need_input_credits > 0) {
      hr = sess.mft->ProcessInput(0, sample.Get(), 0);
      if (FAILED(hr)) {
        setLastError(formatHr("Probe async MFT ProcessInput failed", hr));
        return AINET_ERR_ENCODE_FAILED;
      }
      --sess.need_input_credits;
      ++sess.frame_index;
      ++sess.in_flight_frames;
      sess.drainAsyncEvents(120, true);
    } else if (!sess.mft_is_async) {
      hr = sess.mft->ProcessInput(0, sample.Get(), 0);
      if (FAILED(hr)) {
        setLastError(formatHr("Probe sync MFT ProcessInput failed", hr));
        return AINET_ERR_ENCODE_FAILED;
      }
      ++sess.frame_index;
      ++sess.in_flight_frames;
      size_t rIdx = 0;
      uint32_t rSize = 0;
      if (sess.pullMftOutputToSlot(rIdx, rSize) && rSize > 0) {
        sess.pending_queue.push_back({rIdx, rSize});
      }
    }

    if (!sess.pending_queue.empty()) {
      bool isKf = false;
      const auto front = sess.pending_queue.front();
      sess.pending_queue.pop_front();
      const auto& raw = sess.out_ring[front.ring_idx];
      if (normalizeAccessUnit(
              codec, raw.data(), std::min<size_t>(front.size, raw.size()),
              sess.cached_vps, sess.cached_sps, sess.cached_pps,
              sess.nalu_scratch, sess.ffi_out_slot, isKf) &&
          sess.ffi_out_slot.size() >= 5) {
        if (out_encoded_bytes) {
          *out_encoded_bytes = static_cast<uint32_t>(sess.ffi_out_slot.size());
        }
        return AINET_OK;
      }
    }
  }
  setLastError("Probe encoder produced no output within warm-up frames");
  return AINET_STATUS_NEED_MORE;
}

}  // extern "C"
