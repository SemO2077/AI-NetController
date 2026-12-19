#include "ainet_native.h"
#include "com_raii.hpp"
#include "pipeline_helpers.hpp"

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
#include <timeapi.h>
#include <wincodec.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

using ainet::detail::Box;
using ainet::detail::ComPtr;
using ainet::detail::CoTaskMemGuard;
using ainet::detail::MtaUsageGuard;
using ainet::detail::NaluScratch;
using ainet::detail::ThreadComScope;
using ainet::detail::VariantGuard;
using ainet::detail::clipCursorRects;
using ainet::detail::coalesceDirtyRectsScratch;
using ainet::detail::compositeCursorOntoBgra;
using ainet::detail::convertBgraToNv12Cpu;
using ainet::detail::convertRgbaF16ToBgra8;
using ainet::detail::copyTruncatedUtf8;
using ainet::detail::formatHr;
using ainet::detail::normalizeAccessUnit;
using ainet::detail::normalizeAccessUnitDirect;
using ainet::detail::setLastError;
using ainet::detail::wideToUtf8;

constexpr int kDefaultFps = 60;
constexpr int kDefaultBitrateBps = 8'000'000;
constexpr int kNv12PoolSize = 4;
constexpr size_t kOutRingSize = 4;
constexpr size_t kInitialFfiSlotBytes = 2 * 1024 * 1024;
constexpr uint32_t kMaxMftOutBufBytes = 4 * 1024 * 1024;
constexpr int32_t kMaxAsyncInFlight = 4;
constexpr int64_t kAsyncWatchdogMs = 1500;
constexpr size_t kSwSamplePoolSize = 3;
constexpr double kCooldownSeconds = 1.5;

std::atomic<int> g_timerPeriodRefCount{0};

class TimerPeriodGuard {
 public:
  TimerPeriodGuard() noexcept {
    if (g_timerPeriodRefCount.fetch_add(1, std::memory_order_acq_rel) == 0) {
      ::timeBeginPeriod(1);
    }
    active_ = true;
  }
  TimerPeriodGuard(const TimerPeriodGuard&) = delete;
  TimerPeriodGuard& operator=(const TimerPeriodGuard&) = delete;
  ~TimerPeriodGuard() noexcept {
    if (active_) {
      if (g_timerPeriodRefCount.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        ::timeEndPeriod(1);
      }
      active_ = false;
    }
  }

 private:
  bool active_ = false;
};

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
// WIC JPEG Encoder (BGRA memory -> JPEG byte buffer, with overflow caching)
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
    uint32_t* outWritten,
    std::vector<uint8_t>* outOverflowCache = nullptr,
    std::vector<uint8_t>* scratchBgrBuf = nullptr) {
  if (!wicFactory || !bgra || width == 0 || height == 0 || !outBuf || !outWritten) {
    return E_INVALIDARG;
  }
  const uint64_t minRowBytes = static_cast<uint64_t>(width) * 4ULL;
  const uint64_t totalSrcBytes = static_cast<uint64_t>(stride) * static_cast<uint64_t>(height);
  if (stride < minRowBytes || totalSrcBytes > UINT32_MAX) {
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

  if (IsEqualGUID(pf, GUID_WICPixelFormat32bppBGRA)) {
    hr = frame->WritePixels(height, stride, static_cast<UINT>(totalSrcBytes), const_cast<BYTE*>(bgra));
  } else if (IsEqualGUID(pf, GUID_WICPixelFormat24bppBGR)) {
    // Windows WIC JPEG encoder negotiates 24bppBGR in-place while returning S_OK;
    // passing 32bppBGRA directly shifts every pixel by +1 byte (alpha -> yellow stripes).
    const uint64_t bgrStride64 = ((static_cast<uint64_t>(width) * 3ULL) + 3ULL) & ~3ULL;
    const uint64_t bgrTotal64 = bgrStride64 * static_cast<uint64_t>(height);
    if (bgrTotal64 > UINT32_MAX) {
      return E_INVALIDARG;
    }
    const uint32_t bgrStride = static_cast<uint32_t>(bgrStride64);
    std::vector<uint8_t> localBgr;
    std::vector<uint8_t>& bgrBuf = scratchBgrBuf ? *scratchBgrBuf : localBgr;
    bgrBuf.resize(static_cast<size_t>(bgrTotal64));
    for (uint32_t y = 0; y < height; ++y) {
      const uint8_t* srcRow = bgra + static_cast<size_t>(y) * stride;
      uint8_t* dstRow = bgrBuf.data() + static_cast<size_t>(y) * bgrStride;
      for (uint32_t x = 0; x < width; ++x) {
        dstRow[x * 3 + 0] = srcRow[x * 4 + 0];
        dstRow[x * 3 + 1] = srcRow[x * 4 + 1];
        dstRow[x * 3 + 2] = srcRow[x * 4 + 2];
      }
    }
    hr = frame->WritePixels(height, bgrStride, static_cast<UINT>(bgrTotal64), bgrBuf.data());
  } else {
    ComPtr<IWICBitmap> srcBmp;
    hr = wicFactory->CreateBitmapFromMemory(
        width, height, GUID_WICPixelFormat32bppBGRA, stride,
        static_cast<UINT>(totalSrcBytes), const_cast<BYTE*>(bgra), srcBmp.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !srcBmp) return FAILED(hr) ? hr : E_FAIL;
    ComPtr<IWICFormatConverter> conv;
    hr = wicFactory->CreateFormatConverter(conv.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !conv) return FAILED(hr) ? hr : E_FAIL;
    hr = conv->Initialize(
        srcBmp.Get(), pf, WICBitmapDitherTypeNone, nullptr, 0.0, WICBitmapPaletteTypeCustom);
    if (FAILED(hr)) return hr;
    hr = frame->WriteSource(conv.Get(), nullptr);
  }
  if (FAILED(hr)) return hr;

  hr = frame->Commit();
  if (FAILED(hr)) return hr;
  hr = encoder->Commit();
  if (FAILED(hr)) return hr;

  STATSTG stat{};
  hr = memStream->Stat(&stat, STATFLAG_NONAME);
  if (FAILED(hr)) return hr;
  const uint64_t totalBytes = stat.cbSize.QuadPart;

  LARGE_INTEGER zero{};
  hr = memStream->Seek(zero, STREAM_SEEK_SET, nullptr);
  if (FAILED(hr)) return hr;

  if (totalBytes > outCap) {
    *outWritten = static_cast<uint32_t>(std::min<uint64_t>(totalBytes, UINT32_MAX));
    if (outOverflowCache && totalBytes <= 32ULL * 1024ULL * 1024ULL) {
      outOverflowCache->resize(static_cast<size_t>(totalBytes));
      ULONG readBytes = 0;
      if (SUCCEEDED(memStream->Read(
              outOverflowCache->data(), static_cast<ULONG>(totalBytes), &readBytes)) &&
          readBytes == totalBytes) {
        // Cached successfully for O(1) retry.
      } else {
        outOverflowCache->clear();
      }
    }
    return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
  }

  ULONG readBytes = 0;
  hr = memStream->Read(outBuf, static_cast<ULONG>(totalBytes), &readBytes);
  if (FAILED(hr)) return hr;
  *outWritten = readBytes;
  return S_OK;
}

}  // namespace

struct AinetCaptureSession {
  // Keep process-wide COM MTA and 1 ms timer resolution alive for the full session lifetime.
  // Declared first so they are destroyed strictly AFTER all COM members below.
  MtaUsageGuard mta_guard;
  TimerPeriodGuard timer_period_guard;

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
  std::chrono::steady_clock::time_point next_dupl_retry_at{};
  std::chrono::steady_clock::time_point next_enc_retry_at{};

  // GPU copy of last acquired desktop texture for static/idle keyframe & full-JPEG re-encode
  ComPtr<ID3D11Texture2D> last_desktop_tex;
  DXGI_FORMAT last_desktop_tex_fmt = DXGI_FORMAT_UNKNOWN;
  uint32_t last_desktop_tex_w = 0;
  uint32_t last_desktop_tex_h = 0;
  DXGI_OUTDUPL_FRAME_INFO last_frame_info{};
  bool has_last_desktop_tex = false;

  // VRAM Video Processor (BGRA + Cursor -> NV12)
  ComPtr<ID3D11VideoDevice> video_device;
  ComPtr<ID3D11VideoContext> video_context;
  ComPtr<ID3D11VideoProcessorEnumerator> vp_enum;
  ComPtr<ID3D11VideoProcessor> vp;
  uint32_t vp_src_w = 0;
  uint32_t vp_src_h = 0;
  DXGI_FORMAT vp_src_fmt = DXGI_FORMAT_UNKNOWN;
  UINT vp_max_input_streams = 1;

  // VRAM Video Processor for dirty-JPEG scaling / HDR->BGRA / cursor compositing
  ComPtr<ID3D11VideoProcessorEnumerator> jpeg_vp_enum;
  ComPtr<ID3D11VideoProcessor> jpeg_vp;
  uint32_t jpeg_vp_src_w = 0;
  uint32_t jpeg_vp_src_h = 0;
  uint32_t jpeg_vp_dst_w = 0;
  uint32_t jpeg_vp_dst_h = 0;
  DXGI_FORMAT jpeg_vp_src_fmt = DXGI_FORMAT_UNKNOWN;
  UINT jpeg_vp_max_input_streams = 1;
  ComPtr<ID3D11Texture2D> jpeg_scaled_tex;
  ComPtr<ID3D11VideoProcessorOutputView> jpeg_scaled_out_view;

  // VRAM NV12 surface pool & cached VideoProcessor input views / mirror texture
  struct Nv12Slot {
    ComPtr<ID3D11Texture2D> tex;
    ComPtr<ID3D11VideoProcessorOutputView> out_view;
  };
  std::vector<Nv12Slot> nv12_pool;
  size_t nv12_slot_idx = 0;
  bool use_vp_in_mirror = false;
  std::unordered_map<ID3D11Texture2D*, ComPtr<ID3D11VideoProcessorInputView>> vp_in_view_cache;
  ComPtr<ID3D11Texture2D> vp_in_mirror_tex;
  ComPtr<ID3D11VideoProcessorInputView> vp_in_mirror_view;
  DXGI_FORMAT vp_in_mirror_fmt = DXGI_FORMAT_UNKNOWN;

  // CPU fallback NV12 buffer / texture when ID3D11VideoDevice is unavailable
  std::vector<uint8_t> cpu_nv12_buf;
  std::vector<uint8_t> cpu_bgra_buf;
  ComPtr<ID3D11Texture2D> cpu_nv12_tex;
  uint32_t cpu_nv12_w = 0;
  uint32_t cpu_nv12_h = 0;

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

  // Staging textures (used ONLY for dirty-JPEG / explicit thumbnail / CPU / SW-MFT fallback)
  ComPtr<ID3D11Texture2D> bgra_staging;
  uint32_t bgra_staging_w = 0;
  uint32_t bgra_staging_h = 0;
  DXGI_FORMAT bgra_staging_fmt = DXGI_FORMAT_UNKNOWN;
  ComPtr<ID3D11Texture2D> nv12_staging;
  std::vector<uint8_t> temp_bgra_buf;
  std::vector<uint8_t> temp_bgr24_buf;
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
  bool async_mft_error = false;
  uint32_t mft_out_buf_size = 1024 * 1024;
  std::string mft_backend_name;

  int32_t need_input_credits = 0;
  int32_t in_flight_frames = 0;
  bool has_in_flight_since = false;
  std::chrono::steady_clock::time_point oldest_in_flight_at{};
  std::chrono::steady_clock::time_point last_mft_output_at{};
  bool force_kf_supported = true;
  bool pending_force_kf = true;
  uint64_t frame_index = 0;

  // Last observed cursor metadata (preserved on timeout frames)
  int32_t last_pointer_visible = 0;
  int32_t last_pointer_x = 0;
  int32_t last_pointer_y = 0;

  // Reusable MFT output / 3-slot SW-input sample pool & pre-allocated ring/slot buffers
  ComPtr<IMFSample> reusable_out_sample;
  ComPtr<IMFMediaBuffer> reusable_out_buf;
  struct SwSampleSlot {
    ComPtr<IMFSample> sample;
    ComPtr<IMFMediaBuffer> buf;
    uint32_t bytes = 0;
  };
  SwSampleSlot sw_sample_pool[kSwSamplePoolSize];
  size_t sw_sample_idx = 0;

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
  bool pending_param_sets = false;
  NaluScratch nalu_scratch;

  // Reusable dirty-JPEG scratch vectors & BUFFER_TOO_SMALL cache
  std::vector<uint8_t> dirty_meta_scratch;
  std::vector<AinetDirtyRect> dirty_raw_scratch;
  std::vector<AinetDirtyRect> dirty_coalesced_scratch;
  std::vector<Box> dirty_box_scratch;
  std::vector<Box> dirty_merged_scratch;
  std::vector<uint8_t> last_jpeg_scratch;
  std::vector<AinetDirtyRect> last_jpeg_rects_scratch;
  AinetDirtyJpegInfo last_jpeg_info{};
  bool has_cached_jpeg = false;
  bool last_jpeg_was_force_full = false;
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

  void clearCachedJpeg() noexcept {
    has_cached_jpeg = false;
    last_jpeg_was_force_full = false;
    last_jpeg_info = {};
    last_jpeg_scratch.clear();
    last_jpeg_rects_scratch.clear();
  }

  void releaseJpegVp() noexcept {
    jpeg_scaled_out_view.Reset();
    jpeg_scaled_tex.Reset();
    jpeg_vp.Reset();
    jpeg_vp_enum.Reset();
    jpeg_vp_src_w = 0;
    jpeg_vp_src_h = 0;
    jpeg_vp_dst_w = 0;
    jpeg_vp_dst_h = 0;
    jpeg_vp_src_fmt = DXGI_FORMAT_UNKNOWN;
    jpeg_vp_max_input_streams = 1;
  }

  void releaseDuplication() noexcept {
    clearCachedJpeg();
    cursor_in_view.Reset();
    cursor_tex.Reset();
    has_cursor_shape = false;
    vp_in_view_cache.clear();
    use_vp_in_mirror = false;
    vp_in_mirror_view.Reset();
    vp_in_mirror_tex.Reset();
    vp_in_mirror_fmt = DXGI_FORMAT_UNKNOWN;
    last_desktop_tex.Reset();
    last_desktop_tex_fmt = DXGI_FORMAT_UNKNOWN;
    last_desktop_tex_w = 0;
    last_desktop_tex_h = 0;
    last_frame_info = {};
    has_last_desktop_tex = false;
    cpu_nv12_tex.Reset();
    cpu_nv12_w = 0;
    cpu_nv12_h = 0;
    nv12_pool.clear();
    releaseJpegVp();
    vp.Reset();
    vp_enum.Reset();
    video_context.Reset();
    video_device.Reset();
    vp_src_w = 0;
    vp_src_h = 0;
    vp_src_fmt = DXGI_FORMAT_UNKNOWN;
    vp_max_input_streams = 1;
    bgra_staging.Reset();
    nv12_staging.Reset();
    bgra_staging_w = 0;
    bgra_staging_h = 0;
    bgra_staging_fmt = DXGI_FORMAT_UNKNOWN;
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
    for (auto& slot : sw_sample_pool) {
      slot.sample.Reset();
      slot.buf.Reset();
      slot.bytes = 0;
    }
    sw_sample_idx = 0;
    dxgi_manager.Reset();
    pending_queue.clear();
    out_ring_next = 0;
    cached_vps.clear();
    cached_sps.clear();
    cached_pps.clear();
    pending_param_sets = false;
    mft_d3d_aware = false;
    mft_is_async = false;
    mft_is_hardware = false;
    async_mft_error = false;
    need_input_credits = 0;
    in_flight_frames = 0;
    has_in_flight_since = false;
    oldest_in_flight_at = {};
    last_mft_output_at = {};
    frame_index = 0;
    pending_force_kf = true;
  }

  void enterDuplCooldown(const std::string& reason) {
    setLastError(reason);
    releaseEncoder();
    releaseDuplication();
    const auto until =
        std::chrono::steady_clock::now() +
        std::chrono::milliseconds(static_cast<int64_t>(kCooldownSeconds * 1000.0));
    next_dupl_retry_at = until;
    next_enc_retry_at = until;
  }

  void enterEncCooldown(const std::string& reason) {
    setLastError(reason);
    releaseEncoder();
    next_enc_retry_at =
        std::chrono::steady_clock::now() +
        std::chrono::milliseconds(static_cast<int64_t>(kCooldownSeconds * 1000.0));
  }

  void enterCooldown(const std::string& reason) {
    enterDuplCooldown(reason);
  }

  void saveLastDesktopTexture(ID3D11Texture2D* src, const DXGI_OUTDUPL_FRAME_INFO& info) {
    if (!src || !d3d_device || !d3d_context) return;
    D3D11_TEXTURE2D_DESC td{};
    src->GetDesc(&td);
    if (!last_desktop_tex || last_desktop_tex_w != td.Width ||
        last_desktop_tex_h != td.Height || last_desktop_tex_fmt != td.Format) {
      last_desktop_tex.Reset();
      D3D11_TEXTURE2D_DESC copyDesc = td;
      copyDesc.MipLevels = 1;
      copyDesc.ArraySize = 1;
      copyDesc.SampleDesc.Count = 1;
      copyDesc.SampleDesc.Quality = 0;
      copyDesc.Usage = D3D11_USAGE_DEFAULT;
      copyDesc.CPUAccessFlags = 0;
      copyDesc.MiscFlags = 0;
      copyDesc.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
      if (FAILED(d3d_device->CreateTexture2D(&copyDesc, nullptr, last_desktop_tex.ReleaseAndGetAddressOf()))) {
        copyDesc.BindFlags = 0;
        if (FAILED(d3d_device->CreateTexture2D(&copyDesc, nullptr, last_desktop_tex.ReleaseAndGetAddressOf()))) {
          has_last_desktop_tex = false;
          return;
        }
      }
      last_desktop_tex_w = td.Width;
      last_desktop_tex_h = td.Height;
      last_desktop_tex_fmt = td.Format;
    }
    d3d_context->CopyResource(last_desktop_tex.Get(), src);
    last_frame_info = info;
    has_last_desktop_tex = true;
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

  bool ensureVideoProcessor(uint32_t srcW, uint32_t srcH, DXGI_FORMAT srcFmt = DXGI_FORMAT_B8G8R8A8_UNORM) {
    if (vp && vp_src_w == srcW && vp_src_h == srcH && vp_src_fmt == srcFmt && !nv12_pool.empty()) {
      return true;
    }
    if (!video_device || !video_context) {
      setLastError("ID3D11VideoDevice / ID3D11VideoContext unavailable on current adapter");
      return false;
    }

    vp.Reset();
    vp_enum.Reset();
    cursor_in_view.Reset();
    vp_in_view_cache.clear();
    use_vp_in_mirror = false;
    vp_in_mirror_view.Reset();
    vp_in_mirror_tex.Reset();
    vp_in_mirror_fmt = DXGI_FORMAT_UNKNOWN;
    vp_max_input_streams = 1;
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
    vp_enum->CheckVideoProcessorFormat(srcFmt, &inFmtSupport);
    vp_enum->CheckVideoProcessorFormat(DXGI_FORMAT_NV12, &outFmtSupport);
    if ((inFmtSupport & D3D11_VIDEO_PROCESSOR_FORMAT_SUPPORT_INPUT) == 0 ||
        (outFmtSupport & D3D11_VIDEO_PROCESSOR_FORMAT_SUPPORT_OUTPUT) == 0) {
      setLastError("VideoProcessor lacks input->NV12 hardware conversion support");
      return false;
    }

    D3D11_VIDEO_PROCESSOR_CAPS vpCaps{};
    if (SUCCEEDED(vp_enum->GetVideoProcessorCaps(&vpCaps))) {
      vp_max_input_streams = std::max<UINT>(1, vpCaps.MaxInputStreams);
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
    vp_src_fmt = srcFmt;
    return true;
  }

  bool ensureJpegVideoProcessor(uint32_t srcW, uint32_t srcH, uint32_t dstW, uint32_t dstH, DXGI_FORMAT srcFmt) {
    if (jpeg_vp && jpeg_scaled_tex && jpeg_scaled_out_view &&
        jpeg_vp_src_w == srcW && jpeg_vp_src_h == srcH &&
        jpeg_vp_dst_w == dstW && jpeg_vp_dst_h == dstH &&
        jpeg_vp_src_fmt == srcFmt) {
      return true;
    }
    if (!video_device || !video_context) return false;
    releaseJpegVp();

    D3D11_VIDEO_PROCESSOR_CONTENT_DESC cdesc{};
    cdesc.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    cdesc.InputFrameRate.Numerator = static_cast<UINT>(std::max(1, cfg.fps));
    cdesc.InputFrameRate.Denominator = 1;
    cdesc.InputWidth = srcW;
    cdesc.InputHeight = srcH;
    cdesc.OutputFrameRate.Numerator = static_cast<UINT>(std::max(1, cfg.fps));
    cdesc.OutputFrameRate.Denominator = 1;
    cdesc.OutputWidth = dstW;
    cdesc.OutputHeight = dstH;
    cdesc.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;

    HRESULT hr = video_device->CreateVideoProcessorEnumerator(&cdesc, jpeg_vp_enum.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !jpeg_vp_enum) return false;

    UINT inFmtSupport = 0;
    UINT outFmtSupport = 0;
    jpeg_vp_enum->CheckVideoProcessorFormat(srcFmt, &inFmtSupport);
    jpeg_vp_enum->CheckVideoProcessorFormat(DXGI_FORMAT_B8G8R8A8_UNORM, &outFmtSupport);
    if ((inFmtSupport & D3D11_VIDEO_PROCESSOR_FORMAT_SUPPORT_INPUT) == 0 ||
        (outFmtSupport & D3D11_VIDEO_PROCESSOR_FORMAT_SUPPORT_OUTPUT) == 0) {
      releaseJpegVp();
      return false;
    }

    D3D11_VIDEO_PROCESSOR_CAPS caps{};
    if (SUCCEEDED(jpeg_vp_enum->GetVideoProcessorCaps(&caps))) {
      jpeg_vp_max_input_streams = std::max<UINT>(1, caps.MaxInputStreams);
    }

    hr = video_device->CreateVideoProcessor(jpeg_vp_enum.Get(), 0, jpeg_vp.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !jpeg_vp) {
      releaseJpegVp();
      return false;
    }

    D3D11_VIDEO_PROCESSOR_COLOR_SPACE cs{};
    cs.Usage = 0;
    cs.RGB_Range = 0;
    cs.YCbCr_Matrix = 1;
    cs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
    video_context->VideoProcessorSetStreamColorSpace(jpeg_vp.Get(), 0, &cs);
    video_context->VideoProcessorSetOutputColorSpace(jpeg_vp.Get(), &cs);
    if (dxgi_rotation != DXGI_MODE_ROTATION_IDENTITY) {
      video_context->VideoProcessorSetStreamRotation(
          jpeg_vp.Get(), 0, TRUE, toVpRotation(dxgi_rotation));
    }

    D3D11_TEXTURE2D_DESC td{};
    td.Width = dstW;
    td.Height = dstH;
    td.MipLevels = 1;
    td.ArraySize = 1;
    td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_DEFAULT;
    td.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    hr = d3d_device->CreateTexture2D(&td, nullptr, jpeg_scaled_tex.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !jpeg_scaled_tex) {
      releaseJpegVp();
      return false;
    }

    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC ovDesc{};
    ovDesc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    ovDesc.Texture2D.MipSlice = 0;
    hr = video_device->CreateVideoProcessorOutputView(
        jpeg_scaled_tex.Get(), jpeg_vp_enum.Get(), &ovDesc,
        jpeg_scaled_out_view.ReleaseAndGetAddressOf());
    if (FAILED(hr) || !jpeg_scaled_out_view) {
      releaseJpegVp();
      return false;
    }

    jpeg_vp_src_w = srcW;
    jpeg_vp_src_h = srcH;
    jpeg_vp_dst_w = dstW;
    jpeg_vp_dst_h = dstH;
    jpeg_vp_src_fmt = srcFmt;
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

  bool convertFrameCpuFallbackToNv12(
      ID3D11Texture2D* desktopTex,
      const DXGI_OUTDUPL_FRAME_INFO& info,
      ID3D11Texture2D** outNv12Tex,
      bool* outUsedCpuBuf) {
    if (outNv12Tex) *outNv12Tex = nullptr;
    if (outUsedCpuBuf) *outUsedCpuBuf = false;
    D3D11_TEXTURE2D_DESC tdesc{};
    desktopTex->GetDesc(&tdesc);
    if (!ensureBgraStaging(tdesc.Width, tdesc.Height, tdesc.Format)) {
      setLastError("CPU fallback: failed to create staging texture");
      return false;
    }
    d3d_context->CopyResource(bgra_staging.Get(), desktopTex);
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(d3d_context->Map(bgra_staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) {
      setLastError("CPU fallback: Map staging texture failed");
      return false;
    }

    const uint32_t encW = static_cast<uint32_t>(enc_width);
    const uint32_t encH = static_cast<uint32_t>(enc_height);
    const size_t nv12Bytes = static_cast<size_t>(encW) * encH * 3 / 2;
    cpu_nv12_buf.resize(nv12Bytes);

    if (tdesc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT) {
      const uint32_t bgraPitch = tdesc.Width * 4;
      cpu_bgra_buf.resize(static_cast<size_t>(bgraPitch) * tdesc.Height);
      convertRgbaF16ToBgra8(
          static_cast<const uint8_t*>(mapped.pData), mapped.RowPitch,
          tdesc.Width, tdesc.Height, cpu_bgra_buf.data(), bgraPitch);
      d3d_context->Unmap(bgra_staging.Get(), 0);
      if (cfg.composite_cursor && has_cursor_shape && info.PointerPosition.Visible) {
        compositeCursorOntoBgra(
            cpu_bgra_buf.data(), tdesc.Width, tdesc.Height, bgraPitch,
            pointer_bgra_buf.data(), cursor_w, cursor_h,
            info.PointerPosition.Position.x - cursor_hotspot_x,
            info.PointerPosition.Position.y - cursor_hotspot_y,
            out_width > 0 ? out_width : static_cast<int32_t>(tdesc.Width),
            out_height > 0 ? out_height : static_cast<int32_t>(tdesc.Height));
      }
      convertBgraToNv12Cpu(
          cpu_bgra_buf.data(), tdesc.Width, tdesc.Height, bgraPitch, false,
          cpu_nv12_buf.data(), encW, encH);
    } else if (tdesc.Format == DXGI_FORMAT_B8G8R8A8_UNORM ||
               tdesc.Format == DXGI_FORMAT_R8G8B8A8_UNORM) {
      const bool isRgba = (tdesc.Format == DXGI_FORMAT_R8G8B8A8_UNORM);
      if (cfg.composite_cursor && has_cursor_shape && info.PointerPosition.Visible) {
        const uint32_t bgraPitch = tdesc.Width * 4;
        cpu_bgra_buf.resize(static_cast<size_t>(bgraPitch) * tdesc.Height);
        const auto* base = static_cast<const uint8_t*>(mapped.pData);
        for (uint32_t row = 0; row < tdesc.Height; ++row) {
          std::memcpy(cpu_bgra_buf.data() + static_cast<size_t>(row) * bgraPitch,
                      base + static_cast<size_t>(row) * mapped.RowPitch, bgraPitch);
        }
        d3d_context->Unmap(bgra_staging.Get(), 0);
        compositeCursorOntoBgra(
            cpu_bgra_buf.data(), tdesc.Width, tdesc.Height, bgraPitch,
            pointer_bgra_buf.data(), cursor_w, cursor_h,
            info.PointerPosition.Position.x - cursor_hotspot_x,
            info.PointerPosition.Position.y - cursor_hotspot_y,
            out_width > 0 ? out_width : static_cast<int32_t>(tdesc.Width),
            out_height > 0 ? out_height : static_cast<int32_t>(tdesc.Height));
        convertBgraToNv12Cpu(
            cpu_bgra_buf.data(), tdesc.Width, tdesc.Height, bgraPitch, isRgba,
            cpu_nv12_buf.data(), encW, encH);
      } else {
        convertBgraToNv12Cpu(
            static_cast<const uint8_t*>(mapped.pData), tdesc.Width, tdesc.Height,
            mapped.RowPitch, isRgba, cpu_nv12_buf.data(), encW, encH);
        d3d_context->Unmap(bgra_staging.Get(), 0);
      }
    } else {
      d3d_context->Unmap(bgra_staging.Get(), 0);
      setLastError("CPU fallback: unsupported desktop pixel format");
      return false;
    }

    if (outUsedCpuBuf) *outUsedCpuBuf = true;
    if (outNv12Tex && d3d_device && mft_d3d_aware) {
      if (!cpu_nv12_tex || cpu_nv12_w != encW || cpu_nv12_h != encH) {
        cpu_nv12_tex.Reset();
        D3D11_TEXTURE2D_DESC nd{};
        nd.Width = encW;
        nd.Height = encH;
        nd.MipLevels = 1;
        nd.ArraySize = 1;
        nd.Format = DXGI_FORMAT_NV12;
        nd.SampleDesc.Count = 1;
        nd.Usage = D3D11_USAGE_DEFAULT;
        nd.BindFlags = D3D11_BIND_RENDER_TARGET;
        if (SUCCEEDED(d3d_device->CreateTexture2D(&nd, nullptr, cpu_nv12_tex.ReleaseAndGetAddressOf()))) {
          cpu_nv12_w = encW;
          cpu_nv12_h = encH;
        }
      }
      if (cpu_nv12_tex) {
        d3d_context->UpdateSubresource(cpu_nv12_tex.Get(), 0, nullptr, cpu_nv12_buf.data(), encW, 0);
        *outNv12Tex = cpu_nv12_tex.Get();
        if (outUsedCpuBuf) *outUsedCpuBuf = false;
      }
    }
    return true;
  }

  bool convertFrameInVramToNv12(
      ID3D11Texture2D* desktopTex,
      const DXGI_OUTDUPL_FRAME_INFO& info,
      ID3D11Texture2D** outNv12Tex,
      bool* outUsedCpuBuf = nullptr) {
    if (outUsedCpuBuf) *outUsedCpuBuf = false;
    D3D11_TEXTURE2D_DESC tdesc{};
    desktopTex->GetDesc(&tdesc);

    if (cfg.composite_cursor && info.PointerShapeBufferSize > 0) {
      updateCursorShape(info);
    }

    if (!video_device || !video_context || !ensureVideoProcessor(tdesc.Width, tdesc.Height, tdesc.Format)) {
      return convertFrameCpuFallbackToNv12(desktopTex, info, outNv12Tex, outUsedCpuBuf);
    }

    if (cfg.composite_cursor && has_cursor_shape && cursor_tex && !cursor_in_view) {
      D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivDesc{};
      ivDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
      ivDesc.Texture2D.MipSlice = 0;
      video_device->CreateVideoProcessorInputView(
          cursor_tex.Get(), vp_enum.Get(), &ivDesc, cursor_in_view.ReleaseAndGetAddressOf());
    }

    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivDesc{};
    ivDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    ivDesc.Texture2D.MipSlice = 0;
    ComPtr<ID3D11VideoProcessorInputView> desktopInView;
    HRESULT hr = E_FAIL;

    if (!use_vp_in_mirror) {
      auto it = vp_in_view_cache.find(desktopTex);
      if (it != vp_in_view_cache.end() && it->second) {
        desktopInView = it->second;
        hr = S_OK;
      } else {
        hr = video_device->CreateVideoProcessorInputView(
            desktopTex, vp_enum.Get(), &ivDesc, desktopInView.ReleaseAndGetAddressOf());
        if (SUCCEEDED(hr) && desktopInView) {
          if (vp_in_view_cache.size() >= 8) {
            vp_in_view_cache.clear();
          }
          vp_in_view_cache.emplace(desktopTex, desktopInView);
        } else {
          use_vp_in_mirror = true;
          vp_in_view_cache.clear();
        }
      }
    }

    if (use_vp_in_mirror) {
      // Driver requires a VideoProcessor-compatible VRAM mirror texture (still 0 CPU copy)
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
      return convertFrameCpuFallbackToNv12(desktopTex, info, outNv12Tex, outUsedCpuBuf);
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

    if (cfg.composite_cursor && vp_max_input_streams >= 2 && has_cursor_shape &&
        cursor_in_view && info.PointerPosition.Visible && out_width > 0 && out_height > 0) {
      RECT cSrc{};
      RECT cDst{};
      const int32_t rawX = info.PointerPosition.Position.x - cursor_hotspot_x;
      const int32_t rawY = info.PointerPosition.Position.y - cursor_hotspot_y;
      if (clipCursorRects(rawX, rawY, cursor_w, cursor_h, out_width, out_height, enc_width, enc_height, cSrc, cDst)) {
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
    if (FAILED(hr) && streamCount == 2) {
      // Retry with 1-stream desktop-only blit if driver rejects cursor overlay stream.
      video_context->VideoProcessorSetStreamSourceRect(vp.Get(), 1, FALSE, nullptr);
      video_context->VideoProcessorSetStreamDestRect(vp.Get(), 1, FALSE, nullptr);
      streams[1].Enable = FALSE;
      streams[1].pInputSurface = nullptr;
      hr = video_context->VideoProcessorBlt(
          vp.Get(), slot.out_view.Get(), static_cast<UINT>(frame_index), 1, streams);
    }
    if (FAILED(hr)) {
      vp_in_view_cache.clear();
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

      auto applyCodecApiProperties = [&](ICodecAPI* api) {
        if (!api) return;
        VariantGuard pv;
        pv.SetBool(true);
        api->SetValue(&CODECAPI_AVLowLatencyMode, &pv.var);
        pv.SetUInt32(0);
        api->SetValue(&CODECAPI_AVEncMPVDefaultBPictureCount, &pv.var);
        pv.SetUInt32(eAVEncCommonRateControlMode_CBR);
        api->SetValue(&CODECAPI_AVEncCommonRateControlMode, &pv.var);
        pv.SetUInt32(static_cast<uint32_t>(cfg.bitrate_bps));
        api->SetValue(&CODECAPI_AVEncCommonMeanBitRate, &pv.var);
        pv.SetUInt32(static_cast<uint32_t>(cfg.bitrate_bps));
        api->SetValue(&CODECAPI_AVEncCommonMaxBitRate, &pv.var);
        const uint32_t gop = (cfg.gop_size > 0) ? static_cast<uint32_t>(cfg.gop_size)
                                                : static_cast<uint32_t>(std::max(30, cfg.fps * 2));
        pv.SetUInt32(gop);
        api->SetValue(&CODECAPI_AVEncMPVGOPSize, &pv.var);
      };

      ComPtr<ICodecAPI> capi;
      if (SUCCEEDED(candidateMft.As(&capi)) && capi) {
        applyCodecApiProperties(capi.Get());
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

      // Re-apply ICodecAPI low-latency/B-frame/bitrate/GOP AFTER SetOutputType/SetInputType
      // because several HW drivers reset encoder properties during media-type negotiation.
      if (capi) {
        applyCodecApiProperties(capi.Get());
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

  bool ensureDuplicationInitialized() {
    if (d3d_device && dupl) return true;
    if (std::chrono::steady_clock::now() < next_dupl_retry_at) {
      return false;
    }
    releaseDuplication();
    if (!initDxgiAndD3d11()) {
      enterDuplCooldown(ainet::detail::getLastError());
      return false;
    }
    next_dupl_retry_at = {};
    return true;
  }

  bool ensureEncoderInitialized() {
    if (!ensureDuplicationInitialized()) return false;
    if (mft) return true;
    if (std::chrono::steady_clock::now() < next_enc_retry_at) {
      return false;
    }
    if (!initEncoder()) {
      enterEncCooldown(ainet::detail::getLastError());
      return false;
    }
    next_enc_retry_at = {};
    return true;
  }

  bool recreateReusableOutSample(uint32_t bufSize) {
    reusable_out_sample.Reset();
    reusable_out_buf.Reset();
    if (FAILED(::MFCreateSample(reusable_out_sample.ReleaseAndGetAddressOf())) || !reusable_out_sample) {
      return false;
    }
    if (FAILED(::MFCreateMemoryBuffer(bufSize, reusable_out_buf.ReleaseAndGetAddressOf())) || !reusable_out_buf) {
      reusable_out_sample.Reset();
      return false;
    }
    if (FAILED(reusable_out_sample->AddBuffer(reusable_out_buf.Get()))) {
      reusable_out_sample.Reset();
      reusable_out_buf.Reset();
      return false;
    }
    mft_out_buf_size = bufSize;
    return true;
  }

  void noteInFlightOutputConsumed() noexcept {
    if (in_flight_frames > 0) --in_flight_frames;
    const auto now = std::chrono::steady_clock::now();
    last_mft_output_at = now;
    if (in_flight_frames <= 0) {
      in_flight_frames = 0;
      has_in_flight_since = false;
      oldest_in_flight_at = {};
    } else {
      oldest_in_flight_at = now;
    }
  }

  bool pullMftOutputToSlot(size_t& outRingIdx, uint32_t& outSize) {
    outSize = 0;
    if (!mft) return false;

    HRESULT hr = E_FAIL;
    ComPtr<IMFSample> outSample;
    bool streamChanged = false;

    for (int attempt = 0; attempt < 5; ++attempt) {
      MFT_OUTPUT_DATA_BUFFER odb{};
      if (!mft_provides_samples) {
        if (!reusable_out_sample || !reusable_out_buf) {
          if (!recreateReusableOutSample(mft_out_buf_size)) {
            noteInFlightOutputConsumed();
            setLastError("Failed to allocate MFT output sample buffer");
            return false;
          }
        } else {
          reusable_out_buf->SetCurrentLength(0);
        }
        odb.pSample = reusable_out_sample.Get();
      }

      DWORD status = 0;
      hr = mft->ProcessOutput(0, 1, &odb, &status);
      if (odb.pEvents) {
        odb.pEvents->Release();
        odb.pEvents = nullptr;
      }

      if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
        if (mft_provides_samples && odb.pSample) {
          odb.pSample->Release();
          odb.pSample = nullptr;
        }
        ComPtr<IMFMediaType> newMt;
        if (SUCCEEDED(mft->GetOutputAvailableType(0, 0, newMt.ReleaseAndGetAddressOf())) && newMt) {
          mft->SetOutputType(0, newMt.Get(), 0);
        }
        MFT_OUTPUT_STREAM_INFO osi{};
        if (SUCCEEDED(mft->GetOutputStreamInfo(0, &osi))) {
          mft_provides_samples = (osi.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;
          const uint32_t targetBytes = std::min<uint32_t>(
              kMaxMftOutBufBytes, std::max<uint32_t>(std::max<uint32_t>(osi.cbSize, mft_out_buf_size), 1024 * 1024));
          if (!mft_provides_samples) {
            recreateReusableOutSample(targetBytes);
          } else {
            mft_out_buf_size = targetBytes;
          }
        }
        streamChanged = true;
        continue;
      }

      if (hr == MF_E_BUFFERTOOSMALL && !mft_provides_samples) {
        if (mft_out_buf_size >= kMaxMftOutBufBytes) {
          setLastError("MFT output exceeded 4 MiB max buffer size");
          noteInFlightOutputConsumed();
          return false;
        }
        const uint32_t grown = std::min<uint32_t>(kMaxMftOutBufBytes, mft_out_buf_size * 2);
        if (!recreateReusableOutSample(grown)) {
          setLastError("Failed to grow MFT output buffer");
          noteInFlightOutputConsumed();
          return false;
        }
        continue;
      }

      if (mft_provides_samples && odb.pSample) {
        outSample.Attach(odb.pSample);
      } else if (!mft_provides_samples) {
        outSample = reusable_out_sample;
      }
      break;
    }

    if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
      if (streamChanged) {
        // Stream-change renegotiation consumed this event with no frame emitted yet.
        return false;
      }
      return false;
    }

    if (FAILED(hr) || !outSample) {
      setLastError(formatHr("IMFTransform::ProcessOutput failed", hr));
      noteInFlightOutputConsumed();
      return false;
    }

    ComPtr<IMFMediaBuffer> contig;
    if (FAILED(outSample->ConvertToContiguousBuffer(contig.ReleaseAndGetAddressOf())) || !contig) {
      setLastError("ConvertToContiguousBuffer failed");
      noteInFlightOutputConsumed();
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
      noteInFlightOutputConsumed();
      return true;
    }
    noteInFlightOutputConsumed();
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
        } else if (met == MEError) {
          HRESULT evHr = E_FAIL;
          ev->GetStatus(&evHr);
          setLastError(formatHr("Async MFT emitted MEError", evHr));
          async_mft_error = true;
          break;
        }
        continue;
      }
      if (hr != MF_E_NO_EVENTS_AVAILABLE) {
        setLastError(formatHr("IMFMediaEventGenerator::GetEvent failed", hr));
        async_mft_error = true;
        break;
      }
      if (waitMs <= 0) break;
      if (stopOnOutput && !pending_queue.empty()) break;
      if (need_input_credits > 0) break;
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

  ComPtr<IMFSample> wrapCpuNv12BufferAsSample(int64_t pts100ns, int64_t dur100ns) {
    const uint32_t w = static_cast<uint32_t>(enc_width);
    const uint32_t h = static_cast<uint32_t>(enc_height);
    const uint32_t nv12Bytes = w * h * 3 / 2;
    if (cpu_nv12_buf.size() < nv12Bytes) return nullptr;

    auto& slot = sw_sample_pool[sw_sample_idx % kSwSamplePoolSize];
    sw_sample_idx = (sw_sample_idx + 1) % kSwSamplePoolSize;
    if (!slot.sample || !slot.buf || slot.bytes != nv12Bytes) {
      slot.sample.Reset();
      slot.buf.Reset();
      slot.bytes = 0;
      if (SUCCEEDED(::MFCreateMemoryBuffer(nv12Bytes, slot.buf.ReleaseAndGetAddressOf())) &&
          slot.buf &&
          SUCCEEDED(::MFCreateSample(slot.sample.ReleaseAndGetAddressOf())) &&
          slot.sample) {
        slot.sample->AddBuffer(slot.buf.Get());
        slot.bytes = nv12Bytes;
      }
    }
    if (!slot.buf || !slot.sample) return nullptr;
    BYTE* dst = nullptr;
    if (SUCCEEDED(slot.buf->Lock(&dst, nullptr, nullptr)) && dst) {
      std::memcpy(dst, cpu_nv12_buf.data(), nv12Bytes);
      slot.buf->Unlock();
      slot.buf->SetCurrentLength(nv12Bytes);
      slot.sample->SetSampleTime(pts100ns);
      slot.sample->SetSampleDuration(dur100ns);
      return slot.sample;
    }
    return nullptr;
  }

  ComPtr<IMFSample> wrapNv12TextureAsSample(ID3D11Texture2D* nv12Tex, int64_t pts100ns, int64_t dur100ns) {
    if (!nv12Tex) return nullptr;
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

    // Fallback for SW MFTs that rejected MFT_MESSAGE_SET_D3D_MANAGER: stage NV12 into 3-slot pool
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
    auto& slot = sw_sample_pool[sw_sample_idx % kSwSamplePoolSize];
    sw_sample_idx = (sw_sample_idx + 1) % kSwSamplePoolSize;
    if (!slot.sample || !slot.buf || slot.bytes != nv12Bytes) {
      slot.sample.Reset();
      slot.buf.Reset();
      slot.bytes = 0;
      if (SUCCEEDED(::MFCreateMemoryBuffer(nv12Bytes, slot.buf.ReleaseAndGetAddressOf())) &&
          slot.buf &&
          SUCCEEDED(::MFCreateSample(slot.sample.ReleaseAndGetAddressOf())) &&
          slot.sample) {
        slot.sample->AddBuffer(slot.buf.Get());
        slot.bytes = nv12Bytes;
      }
    }
    ComPtr<IMFSample> sample;
    if (slot.buf && slot.sample) {
      BYTE* dst = nullptr;
      if (SUCCEEDED(slot.buf->Lock(&dst, nullptr, nullptr)) && dst) {
        const auto* src = static_cast<const uint8_t*>(mapped.pData);
        if (mapped.RowPitch == w) {
          std::memcpy(dst, src, nv12Bytes);
        } else {
          const uint32_t totalRows = h + h / 2;
          for (uint32_t row = 0; row < totalRows; ++row) {
            std::memcpy(dst + row * w, src + row * mapped.RowPitch, w);
          }
        }
        slot.buf->Unlock();
        slot.buf->SetCurrentLength(nv12Bytes);
        sample = slot.sample;
        sample->SetSampleTime(pts100ns);
        sample->SetSampleDuration(dur100ns);
      }
    }
    d3d_context->Unmap(nv12_staging.Get(), 0);
    return sample;
  }

  bool triggerForceKeyframe() {
    if (codec_api && force_kf_supported) {
      VariantGuard pv;
      pv.SetUInt32(1);
      if (SUCCEEDED(codec_api->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &pv.var))) {
        return true;
      }
      pv.SetBool(true);
      if (SUCCEEDED(codec_api->SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &pv.var))) {
        return true;
      }
      force_kf_supported = false;
    }
    if (!mft) return false;
    if (!mft_is_async) {
      mft->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
      mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
      return true;
    }

    // Async MFT without CODECAPI_AVEncVideoForceKeyFrame: drain, flush, restart (or recreate).
    drainAsyncEvents(10, false);
    const HRESULT hrFlush = mft->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
    const HRESULT hrStart = SUCCEEDED(hrFlush)
        ? mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)
        : E_FAIL;
    need_input_credits = 0;
    in_flight_frames = 0;
    has_in_flight_since = false;
    oldest_in_flight_at = {};
    pending_queue.clear();
    if (SUCCEEDED(hrFlush) && SUCCEEDED(hrStart)) {
      drainAsyncEvents(25, false);
      return true;
    }
    // Recreate encoder while keeping duplication and last_desktop_tex intact.
    if (initEncoder()) {
      drainAsyncEvents(25, false);
      return true;
    }
    return false;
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

  if (!sess->ensureEncoderInitialized()) {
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
  const int32_t prevEncW = session->enc_width;
  const int32_t prevEncH = session->enc_height;
  const bool sameDevice = session->d3d_device && session->dupl &&
      prev.monitor_index == next.monitor_index &&
      prev.prefer_hardware == next.prefer_hardware;

  session->cfg = next;
  session->next_dupl_retry_at = {};
  session->next_enc_retry_at = {};
  session->clearCachedJpeg();

  if (sameDevice) {
    const int32_t rawW = (next.target_width > 0) ? next.target_width : session->out_width;
    const int32_t rawH = (next.target_height > 0) ? next.target_height : session->out_height;
    const int32_t newEncW = std::clamp(rawW & ~1, 160, 4096);
    const int32_t newEncH = std::clamp(rawH & ~1, 90, 2160);
    const bool sizeChanged = (newEncW != prevEncW || newEncH != prevEncH);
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

    auto resetVpForResize = [&]() {
      session->vp.Reset();
      session->vp_enum.Reset();
      session->cursor_in_view.Reset();
      session->vp_in_view_cache.clear();
      session->use_vp_in_mirror = false;
      session->vp_in_mirror_view.Reset();
      session->vp_in_mirror_tex.Reset();
      session->vp_in_mirror_fmt = DXGI_FORMAT_UNKNOWN;
      session->nv12_pool.clear();
      session->nv12_staging.Reset();
      session->cpu_nv12_tex.Reset();
      session->cpu_nv12_w = 0;
      session->cpu_nv12_h = 0;
      session->releaseJpegVp();
      session->vp_src_w = 0;
      session->vp_src_h = 0;
      session->vp_src_fmt = DXGI_FORMAT_UNKNOWN;
    };

    session->releaseEncoder();
    if (sizeChanged) {
      session->enc_width = newEncW;
      session->enc_height = newEncH;
      resetVpForResize();
    }
    if (session->initEncoder()) {
      return AINET_OK;
    }

    // Preserve failure diagnostic and roll back to previous working config/encoder
    // while keeping DXGI duplication alive (no 1.5s wedged cooldown).
    const std::string failErr = ainet::detail::getLastError();
    session->cfg = prev;
    if (sizeChanged) {
      session->enc_width = prevEncW;
      session->enc_height = prevEncH;
      resetVpForResize();
    }
    session->next_enc_retry_at = {};
    session->initEncoder();
    setLastError(failErr.empty() ? "Encoder reconfigure failed; rolled back" : failErr);
    return AINET_ERR_INIT_FAILED;
  }

  session->releaseEncoder();
  session->releaseDuplication();
  if (session->ensureEncoderInitialized()) {
    return AINET_OK;
  }
  const std::string failErr = ainet::detail::getLastError();
  // Roll back config & clear cooldown so callers can immediately retry/fallback.
  session->cfg = prev;
  session->next_dupl_retry_at = {};
  session->next_enc_retry_at = {};
  setLastError(failErr.empty() ? "Capture reconfigure failed" : failErr);
  return AINET_ERR_INIT_FAILED;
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
          session->nalu_scratch, directOutBuf, directOutCap, written, isKf,
          &hasSlice, &session->pending_param_sets);
      if (st == AINET_ERR_BUFFER_TOO_SMALL) {
        if (outInfo) fillEncodedPacketInfo(session, written, isKf, outInfo);
        return AINET_ERR_BUFFER_TOO_SMALL;
      }
      session->pending_queue.pop_front();
      if (st == AINET_OK && written > 0 && hasSlice) {
        fillEncodedPacketInfo(session, written, isKf, outInfo);
        return AINET_OK;
      }
      // Parameter-set-only AUs are buffered in cached_*/pending_param_sets and never emitted as deltas.
    } else {
      session->pending_queue.pop_front();
      if (normalizeAccessUnit(
              session->cfg.codec, raw.data(), rawLen,
              session->cached_vps, session->cached_sps, session->cached_pps,
              session->nalu_scratch, session->ffi_out_slot, isKf,
              &hasSlice, &session->pending_param_sets) &&
          hasSlice && !session->ffi_out_slot.empty()) {
        fillEncodedPacketInfo(
            session, static_cast<uint32_t>(session->ffi_out_slot.size()), isKf, outInfo);
        return AINET_OK;
      }
    }
  }
  return AINET_STATUS_NEED_MORE;
}

int32_t resetStalledAsyncMft(AinetCaptureSession* session, const std::string& reason) {
  setLastError(reason);
  session->async_mft_error = false;
  if (session->mft) {
    const HRESULT hrFlush = session->mft->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
    const HRESULT hrStart = SUCCEEDED(hrFlush)
        ? session->mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)
        : E_FAIL;
    session->pending_queue.clear();
    session->need_input_credits = 0;
    session->in_flight_frames = 0;
    session->has_in_flight_since = false;
    session->oldest_in_flight_at = {};
    session->pending_force_kf = true;
    session->pending_param_sets = false;
    if (FAILED(hrFlush) || FAILED(hrStart)) {
      session->releaseEncoder();
    }
  } else {
    session->releaseEncoder();
  }
  return AINET_ERR_ENCODE_FAILED;
}

int32_t captureEncodeInternal(
    AinetCaptureSession* session,
    int32_t timeout_ms,
    uint8_t* directOutBuf,
    uint32_t directOutCap,
    AinetEncodedPacketInfo* outInfo) {
  if (outInfo) std::memset(outInfo, 0, sizeof(*outInfo));

  if (!session->ensureEncoderInitialized()) {
    return AINET_ERR_INIT_FAILED;
  }

  // Drain any completed async output first for low-latency queuing.
  if (session->mft_is_async) {
    session->drainAsyncEvents(0, true);
    if (session->async_mft_error) {
      return resetStalledAsyncMft(session, ainet::detail::getLastError());
    }
  }
  if (!session->pending_queue.empty()) {
    const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
    if (st != AINET_STATUS_NEED_MORE) return st;
  }

  if (session->mft_is_async && session->in_flight_frames > 0 && session->has_in_flight_since) {
    const auto stalledMs = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - session->oldest_in_flight_at).count();
    if (stalledMs >= kAsyncWatchdogMs) {
      return resetStalledAsyncMft(
          session,
          "Async MFT output watchdog timeout (" + std::to_string(stalledMs) +
              " ms, in_flight=" + std::to_string(session->in_flight_frames) +
              "); reset/flushed encoder");
    }
  }

  if (session->mft_is_async && session->in_flight_frames >= kMaxAsyncInFlight) {
    session->drainAsyncEvents(std::clamp(timeout_ms, 1, 16), true);
    if (session->async_mft_error) {
      return resetStalledAsyncMft(session, ainet::detail::getLastError());
    }
    if (!session->pending_queue.empty()) {
      const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
      if (st != AINET_STATUS_NEED_MORE) return st;
    }
    if (session->in_flight_frames >= kMaxAsyncInFlight) {
      return AINET_STATUS_NEED_MORE;
    }
  }

  ID3D11Texture2D* nv12Tex = nullptr;
  bool usedCpuNv12 = false;
  bool haveSurface = false;
  const int maxAcquireAttempts = (!session->has_first_frame && !session->has_last_desktop_tex && timeout_ms > 0) ? 3 : 1;

  for (int attempt = 0; attempt < maxAcquireAttempts && !haveSurface; ++attempt) {
    const UINT waitMs = (attempt == 0)
        ? static_cast<UINT>(std::max<int32_t>(0, timeout_ms))
        : 16u;
    DXGI_OUTDUPL_FRAME_INFO finfo{};
    ComPtr<IDXGIResource> res;
    HRESULT hr = session->dupl->AcquireNextFrame(waitMs, &finfo, res.ReleaseAndGetAddressOf());

    if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
      if (session->mft_is_async) {
        session->drainAsyncEvents(0, true);
        if (!session->pending_queue.empty()) {
          const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
          if (st != AINET_STATUS_NEED_MORE) return st;
        }
      }
      if (session->pending_force_kf && session->has_last_desktop_tex && session->last_desktop_tex) {
        DXGI_OUTDUPL_FRAME_INFO reuseInfo = session->last_frame_info;
        reuseInfo.PointerPosition.Visible = session->last_pointer_visible;
        reuseInfo.PointerPosition.Position.x = session->last_pointer_x;
        reuseInfo.PointerPosition.Position.y = session->last_pointer_y;
        reuseInfo.PointerShapeBufferSize = 0;
        if (!session->convertFrameInVramToNv12(
                session->last_desktop_tex.Get(), reuseInfo, &nv12Tex, &usedCpuNv12)) {
          return AINET_ERR_ENCODE_FAILED;
        }
        haveSurface = true;
        break;
      }
      if (attempt + 1 < maxAcquireAttempts) {
        ::Sleep(5);
        continue;
      }
      return AINET_STATUS_TIMEOUT;
    }

    if (FAILED(hr) || !res) {
      if (hr == DXGI_ERROR_ACCESS_LOST || hr == DXGI_ERROR_DEVICE_REMOVED ||
          hr == DXGI_ERROR_SESSION_DISCONNECTED || hr == E_ACCESSDENIED) {
        session->enterDuplCooldown(formatHr("AcquireNextFrame access lost", hr));
        return AINET_ERR_ACCESS_LOST;
      }
      session->enterDuplCooldown(formatHr("AcquireNextFrame failed", hr));
      return AINET_ERR_OS_FAILED;
    }

    struct FrameReleaser {
      IDXGIOutputDuplication* d = nullptr;
      ~FrameReleaser() {
        if (d) d->ReleaseFrame();
      }
    } rel{session->dupl.Get()};

    const bool isMetaOnly =
        (finfo.LastPresentTime.QuadPart == 0 && finfo.AccumulatedFrames == 0);

    if (isMetaOnly && session->has_last_desktop_tex && session->last_desktop_tex) {
      // Preserve last pointer state even on metadata-only frames.
      if (finfo.PointerShapeBufferSize > 0 && session->cfg.composite_cursor) {
        session->updateCursorShape(finfo);
      }
      session->last_pointer_visible = finfo.PointerPosition.Visible ? 1 : 0;
      session->last_pointer_x = finfo.PointerPosition.Position.x;
      session->last_pointer_y = finfo.PointerPosition.Position.y;
      if (session->pending_force_kf) {
        DXGI_OUTDUPL_FRAME_INFO reuseInfo = session->last_frame_info;
        reuseInfo.PointerPosition.Visible = session->last_pointer_visible;
        reuseInfo.PointerPosition.Position.x = session->last_pointer_x;
        reuseInfo.PointerPosition.Position.y = session->last_pointer_y;
        reuseInfo.PointerShapeBufferSize = 0;
        if (!session->convertFrameInVramToNv12(
                session->last_desktop_tex.Get(), reuseInfo, &nv12Tex, &usedCpuNv12)) {
          return AINET_ERR_ENCODE_FAILED;
        }
        haveSurface = true;
        break;
      }
      return AINET_STATUS_TIMEOUT;
    }

    if (isMetaOnly && !session->has_first_frame && attempt + 1 < maxAcquireAttempts) {
      // Briefly retry so a freshly presented frame wins over a metadata-only frame 0.
      if (finfo.PointerShapeBufferSize > 0 && session->cfg.composite_cursor) {
        session->updateCursorShape(finfo);
      }
      ::Sleep(5);
      continue;
    }

    ComPtr<ID3D11Texture2D> desktopTex;
    hr = res.As(&desktopTex);
    if (FAILED(hr) || !desktopTex) {
      session->enterDuplCooldown(formatHr("QI ID3D11Texture2D failed", hr));
      return AINET_ERR_OS_FAILED;
    }

    if (!session->convertFrameInVramToNv12(desktopTex.Get(), finfo, &nv12Tex, &usedCpuNv12)) {
      return AINET_ERR_ENCODE_FAILED;
    }
    session->saveLastDesktopTexture(desktopTex.Get(), finfo);
    session->has_first_frame = true;
    session->last_pointer_visible = finfo.PointerPosition.Visible ? 1 : 0;
    session->last_pointer_x = finfo.PointerPosition.Position.x;
    session->last_pointer_y = finfo.PointerPosition.Position.y;
    haveSurface = true;
    // Release DXGI desktop surface immediately after VideoProcessorBlt/copy.
  }

  if (!haveSurface || (!nv12Tex && !usedCpuNv12)) {
    return AINET_STATUS_TIMEOUT;
  }

  const int64_t dur100ns = std::max<int64_t>(1, 10'000'000LL / session->cfg.fps);
  const int64_t pts100ns = static_cast<int64_t>(session->frame_index) * dur100ns;
  ComPtr<IMFSample> sample = usedCpuNv12
      ? session->wrapCpuNv12BufferAsSample(pts100ns, dur100ns)
      : session->wrapNv12TextureAsSample(nv12Tex, pts100ns, dur100ns);
  if (!sample) {
    setLastError("Failed to wrap NV12 surface into IMFSample");
    return AINET_ERR_ENCODE_FAILED;
  }

  if (session->mft_is_async) {
    if (session->need_input_credits <= 0) {
      session->drainAsyncEvents(std::clamp(timeout_ms > 0 ? timeout_ms / 2 : 8, 2, 16), true);
      if (session->async_mft_error) {
        return resetStalledAsyncMft(session, ainet::detail::getLastError());
      }
      if (!session->pending_queue.empty()) {
        const int32_t st = emitPendingOne(session, directOutBuf, directOutCap, outInfo);
        if (st != AINET_STATUS_NEED_MORE) return st;
      }
    }
    if (session->need_input_credits <= 0) {
      return AINET_STATUS_NEED_MORE;
    }
  }

  bool forcedKf = false;
  if (session->pending_force_kf || session->frame_index == 0) {
    forcedKf = session->triggerForceKeyframe();
    if (session->mft_is_async && session->need_input_credits <= 0) {
      // Flush/recreate cleared input credits; keep pending_force_kf set until input is accepted.
      return AINET_STATUS_NEED_MORE;
    }
  }

  HRESULT hr = session->mft->ProcessInput(0, sample.Get(), 0);
  if (FAILED(hr)) {
    setLastError(formatHr("IMFTransform::ProcessInput failed", hr));
    return AINET_ERR_ENCODE_FAILED;
  }
  if (forcedKf) {
    session->pending_force_kf = false;
  }
  ++session->frame_index;
  if (session->in_flight_frames == 0) {
    session->has_in_flight_since = true;
    session->oldest_in_flight_at = std::chrono::steady_clock::now();
  }
  ++session->in_flight_frames;

  if (session->mft_is_async) {
    session->need_input_credits = std::max<int32_t>(0, session->need_input_credits - 1);
    const int frameMs = std::max(1, 1000 / std::max(1, session->cfg.fps));
    const int drainMs = std::clamp(frameMs / 2, 2, 16);
    session->drainAsyncEvents(drainMs, true);
    if (session->async_mft_error) {
      return resetStalledAsyncMft(session, ainet::detail::getLastError());
    }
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
  if (!session->ensureDuplicationInitialized() || !session->ensureWicFactory()) {
    return AINET_ERR_INIT_FAILED;
  }

  // O(1) retry path: serve cached JPEG bytes from prior BUFFER_TOO_SMALL without losing full frame.
  if (session->has_cached_jpeg && !session->last_jpeg_scratch.empty()) {
    const uint32_t cachedLen = static_cast<uint32_t>(session->last_jpeg_scratch.size());
    if (out_jpeg_capacity < cachedLen) {
      if (out_info) out_info->jpeg_bytes_written = cachedLen;
      return AINET_ERR_BUFFER_TOO_SMALL;
    }
    std::memcpy(out_jpeg_buf, session->last_jpeg_scratch.data(), cachedLen);
    if (out_dirty_rects && max_dirty_rects > 0 && !session->last_jpeg_rects_scratch.empty()) {
      const size_t n = std::min(
          session->last_jpeg_rects_scratch.size(), static_cast<size_t>(max_dirty_rects));
      std::memcpy(out_dirty_rects, session->last_jpeg_rects_scratch.data(), n * sizeof(AinetDirtyRect));
    }
    if (out_info) {
      *out_info = session->last_jpeg_info;
      out_info->jpeg_bytes_written = cachedLen;
    }
    if (session->last_jpeg_was_force_full) {
      session->pending_force_kf = false;
    }
    session->clearCachedJpeg();
    return AINET_OK;
  }

  const bool forceFull = !session->has_first_frame || session->pending_force_kf;
  bool isFullFrame = forceFull;
  auto& coalesced = session->dirty_coalesced_scratch;
  coalesced.clear();

  ComPtr<ID3D11Texture2D> sourceTex;
  DXGI_OUTDUPL_FRAME_INFO finfo{};
  bool acquiredFresh = false;
  const int maxAcquireAttempts = (!session->has_first_frame && !session->has_last_desktop_tex && timeout_ms > 0) ? 3 : 1;

  for (int attempt = 0; attempt < maxAcquireAttempts; ++attempt) {
    const UINT waitMs = (attempt == 0)
        ? static_cast<UINT>(std::max<int32_t>(0, timeout_ms))
        : 16u;
    ComPtr<IDXGIResource> res;
    HRESULT hr = session->dupl->AcquireNextFrame(waitMs, &finfo, res.ReleaseAndGetAddressOf());
    if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
      if (forceFull && session->has_last_desktop_tex && session->last_desktop_tex) {
        sourceTex = session->last_desktop_tex;
        finfo = session->last_frame_info;
        finfo.PointerPosition.Visible = session->last_pointer_visible;
        finfo.PointerPosition.Position.x = session->last_pointer_x;
        finfo.PointerPosition.Position.y = session->last_pointer_y;
        finfo.PointerShapeBufferSize = 0;
        isFullFrame = true;
        break;
      }
      if (attempt + 1 < maxAcquireAttempts) {
        ::Sleep(5);
        continue;
      }
      return AINET_STATUS_TIMEOUT;
    }
    if (FAILED(hr) || !res) {
      if (hr == DXGI_ERROR_ACCESS_LOST || hr == DXGI_ERROR_DEVICE_REMOVED ||
          hr == DXGI_ERROR_SESSION_DISCONNECTED || hr == E_ACCESSDENIED) {
        session->enterDuplCooldown(formatHr("AcquireNextFrame access lost", hr));
        return AINET_ERR_ACCESS_LOST;
      }
      session->enterDuplCooldown(formatHr("AcquireNextFrame failed", hr));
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
      ~FrameReleaser() { releaseNow(); }
    } rel{session->dupl.Get()};

    const bool isMetaOnly =
        (finfo.LastPresentTime.QuadPart == 0 && finfo.AccumulatedFrames == 0);

    if (session->cfg.composite_cursor && finfo.PointerShapeBufferSize > 0) {
      session->updateCursorShape(finfo);
    }

    if (isMetaOnly && session->has_last_desktop_tex && session->last_desktop_tex) {
      session->last_pointer_visible = finfo.PointerPosition.Visible ? 1 : 0;
      session->last_pointer_x = finfo.PointerPosition.Position.x;
      session->last_pointer_y = finfo.PointerPosition.Position.y;
      if (!forceFull) {
        return AINET_STATUS_TIMEOUT;
      }
      sourceTex = session->last_desktop_tex;
      finfo = session->last_frame_info;
      finfo.PointerPosition.Visible = session->last_pointer_visible;
      finfo.PointerPosition.Position.x = session->last_pointer_x;
      finfo.PointerPosition.Position.y = session->last_pointer_y;
      finfo.PointerShapeBufferSize = 0;
      isFullFrame = true;
      break;
    }

    if (isMetaOnly && !session->has_first_frame && attempt + 1 < maxAcquireAttempts) {
      ::Sleep(5);
      continue;
    }

    ComPtr<ID3D11Texture2D> desktopTex;
    if (FAILED(res.As(&desktopTex)) || !desktopTex) return AINET_ERR_OS_FAILED;

    D3D11_TEXTURE2D_DESC td{};
    desktopTex->GetDesc(&td);
    const int32_t w = static_cast<int32_t>(td.Width);
    const int32_t h = static_cast<int32_t>(td.Height);

    if (!forceFull && finfo.TotalMetadataBufferSize > 0) {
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
    } else if (!forceFull && isMetaOnly) {
      return AINET_STATUS_TIMEOUT;
    }

    // Save a GPU copy before ReleaseFrame so static/force-full retries & VP scaling stay safe.
    session->saveLastDesktopTexture(desktopTex.Get(), finfo);
    session->last_pointer_visible = finfo.PointerPosition.Visible ? 1 : 0;
    session->last_pointer_x = finfo.PointerPosition.Position.x;
    session->last_pointer_y = finfo.PointerPosition.Position.y;
    sourceTex = session->has_last_desktop_tex ? session->last_desktop_tex : desktopTex;
    acquiredFresh = true;
    // Release DXGI surface immediately before scaling, Map, and WIC encode.
    desktopTex.Reset();
    res.Reset();
    rel.releaseNow();
    break;
  }

  if (!sourceTex) {
    return AINET_STATUS_TIMEOUT;
  }

  D3D11_TEXTURE2D_DESC tdesc{};
  sourceTex->GetDesc(&tdesc);
  if (tdesc.Format != DXGI_FORMAT_B8G8R8A8_UNORM &&
      tdesc.Format != DXGI_FORMAT_R8G8B8A8_UNORM &&
      tdesc.Format != DXGI_FORMAT_R16G16B16A16_FLOAT) {
    return AINET_ERR_NOT_SUPPORTED;
  }

  const uint32_t srcW = tdesc.Width;
  const uint32_t srcH = tdesc.Height;
  const uint32_t targetW = static_cast<uint32_t>(
      session->enc_width > 0 ? session->enc_width : static_cast<int32_t>(srcW));
  const uint32_t targetH = static_cast<uint32_t>(
      session->enc_height > 0 ? session->enc_height : static_cast<int32_t>(srcH));

  // Prefer GPU scaling + HDR->BGRA8 + cursor compositing via VideoProcessor when available.
  ComPtr<ID3D11Texture2D> readyTex = sourceTex;
  DXGI_FORMAT readyFmt = tdesc.Format;
  uint32_t frameW = srcW;
  uint32_t frameH = srcH;
  bool gpuCursorComposited = false;

  if (session->ensureJpegVideoProcessor(srcW, srcH, targetW, targetH, tdesc.Format)) {
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC ivDesc{};
    ivDesc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    ivDesc.Texture2D.MipSlice = 0;
    ComPtr<ID3D11VideoProcessorInputView> inView;
    HRESULT vpHr = session->video_device->CreateVideoProcessorInputView(
        sourceTex.Get(), session->jpeg_vp_enum.Get(), &ivDesc, inView.ReleaseAndGetAddressOf());
    if (SUCCEEDED(vpHr) && inView) {
      const RECT sRect{0, 0, static_cast<LONG>(srcW), static_cast<LONG>(srcH)};
      const RECT dRect{0, 0, static_cast<LONG>(targetW), static_cast<LONG>(targetH)};
      session->video_context->VideoProcessorSetStreamSourceRect(session->jpeg_vp.Get(), 0, TRUE, &sRect);
      session->video_context->VideoProcessorSetStreamDestRect(session->jpeg_vp.Get(), 0, TRUE, &dRect);
      session->video_context->VideoProcessorSetOutputTargetRect(session->jpeg_vp.Get(), TRUE, &dRect);

      D3D11_VIDEO_PROCESSOR_STREAM streams[2]{};
      streams[0].Enable = TRUE;
      streams[0].pInputSurface = inView.Get();
      UINT streamCount = 1;

      ComPtr<ID3D11VideoProcessorInputView> jCursorView;
      if (session->cfg.composite_cursor && session->jpeg_vp_max_input_streams >= 2 &&
          session->has_cursor_shape && session->cursor_tex && finfo.PointerPosition.Visible) {
        if (SUCCEEDED(session->video_device->CreateVideoProcessorInputView(
                session->cursor_tex.Get(), session->jpeg_vp_enum.Get(), &ivDesc,
                jCursorView.ReleaseAndGetAddressOf())) &&
            jCursorView) {
          RECT cSrc{};
          RECT cDst{};
          if (clipCursorRects(
                  finfo.PointerPosition.Position.x - session->cursor_hotspot_x,
                  finfo.PointerPosition.Position.y - session->cursor_hotspot_y,
                  session->cursor_w, session->cursor_h,
                  static_cast<int32_t>(srcW), static_cast<int32_t>(srcH),
                  static_cast<int32_t>(targetW), static_cast<int32_t>(targetH),
                  cSrc, cDst)) {
            session->video_context->VideoProcessorSetStreamSourceRect(session->jpeg_vp.Get(), 1, TRUE, &cSrc);
            session->video_context->VideoProcessorSetStreamDestRect(session->jpeg_vp.Get(), 1, TRUE, &cDst);
            session->video_context->VideoProcessorSetStreamAlpha(session->jpeg_vp.Get(), 1, TRUE, 1.0f);
            streams[1].Enable = TRUE;
            streams[1].pInputSurface = jCursorView.Get();
            streamCount = 2;
          }
        }
      }

      vpHr = session->video_context->VideoProcessorBlt(
          session->jpeg_vp.Get(), session->jpeg_scaled_out_view.Get(), 0, streamCount, streams);
      if (FAILED(vpHr) && streamCount == 2) {
        streams[1].Enable = FALSE;
        streams[1].pInputSurface = nullptr;
        streamCount = 1;
        vpHr = session->video_context->VideoProcessorBlt(
            session->jpeg_vp.Get(), session->jpeg_scaled_out_view.Get(), 0, 1, streams);
      }
      if (SUCCEEDED(vpHr)) {
        readyTex = session->jpeg_scaled_tex;
        readyFmt = DXGI_FORMAT_B8G8R8A8_UNORM;
        frameW = targetW;
        frameH = targetH;
        gpuCursorComposited = (streamCount == 2);
      }
    }
  }

  // Scale coalesced dirty rects from source desktop space into output frame space.
  std::vector<AinetDirtyRect> scaledRects;
  if (!isFullFrame && !coalesced.empty()) {
    const double sx = static_cast<double>(frameW) / static_cast<double>(srcW);
    const double sy = static_cast<double>(frameH) / static_cast<double>(srcH);
    const int32_t iFrameW = static_cast<int32_t>(frameW);
    const int32_t iFrameH = static_cast<int32_t>(frameH);
    scaledRects.reserve(std::min<size_t>(coalesced.size(), 32));
    for (const auto& r : coalesced) {
      if (scaledRects.size() >= 32) break;
      const int32_t x0 = std::clamp<int32_t>(static_cast<int32_t>(std::floor(r.x * sx)), 0, iFrameW);
      const int32_t y0 = std::clamp<int32_t>(static_cast<int32_t>(std::floor(r.y * sy)), 0, iFrameH);
      const int32_t x1 = std::clamp<int32_t>(
          static_cast<int32_t>(std::ceil((r.x + r.width) * sx)), x0, iFrameW);
      const int32_t y1 = std::clamp<int32_t>(
          static_cast<int32_t>(std::ceil((r.y + r.height) * sy)), y0, iFrameH);
      if (x1 > x0 && y1 > y0) {
        scaledRects.push_back({x0, y0, x1 - x0, y1 - y0});
      }
    }
    if (scaledRects.empty()) {
      isFullFrame = true;
    }
  }

  // ABI-safe multi-tile contract:
  // - Single coalesced tile (count == 1): crop exact tile JPEG, is_full_frame = 0, dirty_rect_count = 1.
  // - Multiple coalesced tiles (2..32): encode full scaled frame JPEG with is_full_frame = 1
  //   so legacy single-JPEG callers never mis-paint a union box into rects[0], while still
  //   writing all individual coalesced tiles into out_dirty_rects[0..count-1] & dirty_rect_count = count.
  const bool singleTileCrop = (!isFullFrame && scaledRects.size() == 1);
  const int32_t cropX = singleTileCrop ? scaledRects[0].x : 0;
  const int32_t cropY = singleTileCrop ? scaledRects[0].y : 0;
  const int32_t cropW = singleTileCrop ? scaledRects[0].width : static_cast<int32_t>(frameW);
  const int32_t cropH = singleTileCrop ? scaledRects[0].height : static_cast<int32_t>(frameH);
  const int32_t reportedFullFrame = singleTileCrop ? 0 : 1;
  const int32_t reportedRectCount =
      (isFullFrame || scaledRects.empty()) ? -1 : static_cast<int32_t>(scaledRects.size());

  if (!session->ensureBgraStaging(frameW, frameH, readyFmt)) {
    return AINET_ERR_OS_FAILED;
  }

  if (singleTileCrop) {
    D3D11_BOX box{
        static_cast<UINT>(cropX), static_cast<UINT>(cropY), 0,
        static_cast<UINT>(cropX + cropW), static_cast<UINT>(cropY + cropH), 1};
    session->d3d_context->CopySubresourceRegion(
        session->bgra_staging.Get(), 0, 0, 0, 0, readyTex.Get(), 0, &box);
  } else {
    session->d3d_context->CopyResource(session->bgra_staging.Get(), readyTex.Get());
  }

  D3D11_MAPPED_SUBRESOURCE mapped{};
  if (FAILED(session->d3d_context->Map(session->bgra_staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) {
    return AINET_ERR_OS_FAILED;
  }

  const uint32_t rowBytes = static_cast<uint32_t>(cropW) * 4;
  const uint8_t* encodePtr = nullptr;
  uint32_t encodeStride = 0;

  if (readyFmt == DXGI_FORMAT_B8G8R8A8_UNORM &&
      (gpuCursorComposited || !session->cfg.composite_cursor || !session->has_cursor_shape || !finfo.PointerPosition.Visible)) {
    encodePtr = static_cast<const uint8_t*>(mapped.pData);
    encodeStride = mapped.RowPitch;
  } else {
    session->temp_bgra_buf.resize(static_cast<size_t>(rowBytes) * cropH);
    const auto* base = static_cast<const uint8_t*>(mapped.pData);
    if (readyFmt == DXGI_FORMAT_R16G16B16A16_FLOAT) {
      convertRgbaF16ToBgra8(
          base, mapped.RowPitch, static_cast<uint32_t>(cropW), static_cast<uint32_t>(cropH),
          session->temp_bgra_buf.data(), rowBytes);
    } else if (readyFmt == DXGI_FORMAT_R8G8B8A8_UNORM) {
      for (int32_t row = 0; row < cropH; ++row) {
        const uint8_t* srcRow = base + static_cast<size_t>(row) * mapped.RowPitch;
        uint8_t* dstRow = session->temp_bgra_buf.data() + static_cast<size_t>(row) * rowBytes;
        std::memcpy(dstRow, srcRow, rowBytes);
        for (uint32_t px = 0; px < rowBytes; px += 4) {
          std::swap(dstRow[px], dstRow[px + 2]);
        }
      }
    } else {
      for (int32_t row = 0; row < cropH; ++row) {
        const uint8_t* srcRow = base + static_cast<size_t>(row) * mapped.RowPitch;
        uint8_t* dstRow = session->temp_bgra_buf.data() + static_cast<size_t>(row) * rowBytes;
        std::memcpy(dstRow, srcRow, rowBytes);
      }
    }

    if (!gpuCursorComposited && session->cfg.composite_cursor &&
        session->has_cursor_shape && finfo.PointerPosition.Visible) {
      const double sx = static_cast<double>(frameW) / static_cast<double>(srcW);
      const double sy = static_cast<double>(frameH) / static_cast<double>(srcH);
      const int32_t curRawX =
          static_cast<int32_t>(std::lround((finfo.PointerPosition.Position.x - session->cursor_hotspot_x) * sx)) - cropX;
      const int32_t curRawY =
          static_cast<int32_t>(std::lround((finfo.PointerPosition.Position.y - session->cursor_hotspot_y) * sy)) - cropY;
      compositeCursorOntoBgra(
          session->temp_bgra_buf.data(),
          static_cast<uint32_t>(cropW), static_cast<uint32_t>(cropH), rowBytes,
          session->pointer_bgra_buf.data(), session->cursor_w, session->cursor_h,
          curRawX, curRawY, cropW, cropH);
    }
    encodePtr = session->temp_bgra_buf.data();
    encodeStride = rowBytes;
  }

  const int32_t quality = jpeg_quality > 0 ? jpeg_quality : 85;
  uint32_t jpegLen = 0;
  session->last_jpeg_scratch.clear();
  HRESULT hr = encodeBgraToJpeg(
      session->wic_factory.Get(),
      encodePtr,
      static_cast<uint32_t>(cropW),
      static_cast<uint32_t>(cropH),
      encodeStride,
      quality,
      out_jpeg_buf,
      out_jpeg_capacity,
      &jpegLen,
      &session->last_jpeg_scratch,
      &session->temp_bgr24_buf);
  session->d3d_context->Unmap(session->bgra_staging.Get(), 0);

  if (acquiredFresh) {
    session->has_first_frame = true;
  }

  AinetDirtyJpegInfo resultInfo{};
  resultInfo.jpeg_bytes_written = jpegLen;
  resultInfo.frame_width = frameW;
  resultInfo.frame_height = frameH;
  resultInfo.dirty_rect_count = reportedRectCount;
  resultInfo.is_full_frame = reportedFullFrame;
  resultInfo.pointer_visible = finfo.PointerPosition.Visible ? 1 : 0;
  resultInfo.pointer_x = finfo.PointerPosition.Position.x;
  resultInfo.pointer_y = finfo.PointerPosition.Position.y;
  resultInfo.timestamp_us = steadyNowUs();

  if (hr == HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER)) {
    if (!session->last_jpeg_scratch.empty()) {
      session->has_cached_jpeg = true;
      session->last_jpeg_was_force_full = (forceFull && reportedFullFrame == 1);
      session->last_jpeg_info = resultInfo;
      session->last_jpeg_rects_scratch = scaledRects;
    }
    if (out_info) out_info->jpeg_bytes_written = jpegLen;
    return AINET_ERR_BUFFER_TOO_SMALL;
  }
  if (FAILED(hr)) {
    session->clearCachedJpeg();
    setLastError(formatHr("WIC JPEG encode failed", hr));
    return AINET_ERR_ENCODE_FAILED;
  }

  // Clear pending_force_kf ONLY after WIC encode succeeded AND fit in caller's buffer.
  if (forceFull && reportedFullFrame == 1) {
    session->pending_force_kf = false;
  }
  session->clearCachedJpeg();

  if (out_dirty_rects && max_dirty_rects > 0 && !scaledRects.empty()) {
    const size_t n = std::min(scaledRects.size(), static_cast<size_t>(max_dirty_rects));
    std::memcpy(out_dirty_rects, scaledRects.data(), n * sizeof(AinetDirtyRect));
  }
  if (out_info) {
    *out_info = resultInfo;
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
  if (!session->ensureDuplicationInitialized()) return AINET_ERR_INIT_FAILED;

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
    bool usedCpuNv12 = false;
    if (!sess.convertFrameInVramToNv12(bgraTex.Get(), finfo, &nv12Tex, &usedCpuNv12) ||
        (!nv12Tex && !usedCpuNv12)) {
      return AINET_ERR_ENCODE_FAILED;
    }
    const int64_t dur = 333'333;
    const int64_t pts = static_cast<int64_t>(f) * dur;
    ComPtr<IMFSample> sample = usedCpuNv12
        ? sess.wrapCpuNv12BufferAsSample(pts, dur)
        : sess.wrapNv12TextureAsSample(nv12Tex, pts, dur);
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
      if (sess.in_flight_frames == 0) {
        sess.has_in_flight_since = true;
        sess.oldest_in_flight_at = std::chrono::steady_clock::now();
      }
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

    while (!sess.pending_queue.empty()) {
      bool isKf = false;
      bool hasSlice = false;
      const auto front = sess.pending_queue.front();
      sess.pending_queue.pop_front();
      const auto& raw = sess.out_ring[front.ring_idx];
      if (normalizeAccessUnit(
              codec, raw.data(), std::min<size_t>(front.size, raw.size()),
              sess.cached_vps, sess.cached_sps, sess.cached_pps,
              sess.nalu_scratch, sess.ffi_out_slot, isKf,
              &hasSlice, &sess.pending_param_sets) &&
          hasSlice && sess.ffi_out_slot.size() >= 5) {
        if (out_encoded_bytes) {
          *out_encoded_bytes = static_cast<uint32_t>(sess.ffi_out_slot.size());
        }
        return AINET_OK;
      }
    }
  }
  setLastError("Probe encoder produced no VCL slice output within warm-up frames");
  return AINET_STATUS_NEED_MORE;
}

}  // extern "C"
