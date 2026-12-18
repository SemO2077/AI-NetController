#pragma once

#include <windows.h>
#include <objbase.h>
#include <oaidl.h>
#include <propidl.h>

#include <cstdio>
#include <cstdint>
#include <cstring>
#include <string>
#include <string_view>
#include <utility>

#if defined(_WIN64)
static_assert(sizeof(PROPVARIANT) == 24, "64-bit PROPVARIANT must be 24 bytes");
static_assert(sizeof(VARIANT) == 24, "64-bit VARIANT must be 24 bytes");
#endif

namespace ainet::detail {

template <typename T>
class ComPtr {
 public:
  ComPtr() noexcept = default;
  ComPtr(std::nullptr_t) noexcept {}
  explicit ComPtr(T* ptr) noexcept : ptr_(ptr) {
    if (ptr_) ptr_->AddRef();
  }
  ComPtr(const ComPtr& other) noexcept : ptr_(other.ptr_) {
    if (ptr_) ptr_->AddRef();
  }
  ComPtr(ComPtr&& other) noexcept : ptr_(other.ptr_) {
    other.ptr_ = nullptr;
  }
  ~ComPtr() noexcept { Reset(); }

  ComPtr& operator=(std::nullptr_t) noexcept {
    Reset();
    return *this;
  }
  ComPtr& operator=(const ComPtr& other) noexcept {
    if (this != &other) {
      ComPtr tmp(other);
      Swap(tmp);
    }
    return *this;
  }
  ComPtr& operator=(ComPtr&& other) noexcept {
    if (this != &other) {
      Reset();
      ptr_ = other.ptr_;
      other.ptr_ = nullptr;
    }
    return *this;
  }

  void Swap(ComPtr& other) noexcept {
    T* tmp = ptr_;
    ptr_ = other.ptr_;
    other.ptr_ = tmp;
  }

  T* Get() const noexcept { return ptr_; }
  T* operator->() const noexcept { return ptr_; }
  explicit operator bool() const noexcept { return ptr_ != nullptr; }

  T** GetAddressOf() noexcept { return &ptr_; }
  T** ReleaseAndGetAddressOf() noexcept {
    Reset();
    return &ptr_;
  }
  void** ReleaseAndGetVoidAddressOf() noexcept {
    Reset();
    return reinterpret_cast<void**>(&ptr_);
  }

  void Attach(T* ptr) noexcept {
    if (ptr_ != ptr) {
      Reset();
      ptr_ = ptr;
    }
  }
  T* Detach() noexcept {
    T* p = ptr_;
    ptr_ = nullptr;
    return p;
  }

  void Reset() noexcept {
    if (ptr_) {
      ptr_->Release();
      ptr_ = nullptr;
    }
  }

  template <typename U>
  HRESULT As(ComPtr<U>* out) const noexcept {
    if (!ptr_ || !out) return E_POINTER;
    return ptr_->QueryInterface(__uuidof(U), out->ReleaseAndGetVoidAddressOf());
  }

 private:
  T* ptr_ = nullptr;
};

class HandleGuard {
 public:
  HandleGuard() noexcept = default;
  explicit HandleGuard(HANDLE h) noexcept : h_(h) {}
  HandleGuard(const HandleGuard&) = delete;
  HandleGuard& operator=(const HandleGuard&) = delete;
  HandleGuard(HandleGuard&& other) noexcept : h_(other.h_) { other.h_ = nullptr; }
  HandleGuard& operator=(HandleGuard&& other) noexcept {
    if (this != &other) {
      Reset();
      h_ = other.h_;
      other.h_ = nullptr;
    }
    return *this;
  }
  ~HandleGuard() noexcept { Reset(); }

  void Reset(HANDLE h = nullptr) noexcept {
    if (h_ && h_ != INVALID_HANDLE_VALUE) {
      ::CloseHandle(h_);
    }
    h_ = h;
  }
  HANDLE Get() const noexcept { return h_; }
  HANDLE Release() noexcept {
    HANDLE tmp = h_;
    h_ = nullptr;
    return tmp;
  }
  explicit operator bool() const noexcept {
    return h_ != nullptr && h_ != INVALID_HANDLE_VALUE;
  }

 private:
  HANDLE h_ = nullptr;
};

template <typename T>
class CoTaskMemGuard {
 public:
  CoTaskMemGuard() noexcept = default;
  ~CoTaskMemGuard() noexcept { Reset(); }
  CoTaskMemGuard(const CoTaskMemGuard&) = delete;
  CoTaskMemGuard& operator=(const CoTaskMemGuard&) = delete;
  T** Put() noexcept {
    Reset();
    return &ptr_;
  }
  T* Get() const noexcept { return ptr_; }
  void Reset() noexcept {
    if (ptr_) {
      ::CoTaskMemFree(ptr_);
      ptr_ = nullptr;
    }
  }

 private:
  T* ptr_ = nullptr;
};

struct PropVarGuard {
  PROPVARIANT pv{};
  PropVarGuard() noexcept { ::PropVariantInit(&pv); }
  ~PropVarGuard() noexcept { ::PropVariantClear(&pv); }
  PropVarGuard(const PropVarGuard&) = delete;
  PropVarGuard& operator=(const PropVarGuard&) = delete;

  void SetUInt32(uint32_t v) noexcept {
    ::PropVariantClear(&pv);
    pv.vt = VT_UI4;
    pv.ulVal = v;
  }
  void SetBool(bool v) noexcept {
    ::PropVariantClear(&pv);
    pv.vt = VT_BOOL;
    pv.boolVal = v ? VARIANT_TRUE : VARIANT_FALSE;
  }
};

struct VariantGuard {
  VARIANT var{};
  VariantGuard() noexcept { ::VariantInit(&var); }
  ~VariantGuard() noexcept { ::VariantClear(&var); }
  VariantGuard(const VariantGuard&) = delete;
  VariantGuard& operator=(const VariantGuard&) = delete;

  void SetUInt32(uint32_t v) noexcept {
    ::VariantClear(&var);
    var.vt = VT_UI4;
    var.ulVal = v;
  }
  void SetBool(bool v) noexcept {
    ::VariantClear(&var);
    var.vt = VT_BOOL;
    var.boolVal = v ? VARIANT_TRUE : VARIANT_FALSE;
  }
};

// Keeps the process-wide COM MTA apartment alive while an object such as
// AinetCaptureSession holds live MTA COM interfaces across thread/call exits.
class MtaUsageGuard {
 public:
  MtaUsageGuard() noexcept {
    HRESULT hr = ::CoIncrementMTAUsage(&cookie_);
    ok_ = SUCCEEDED(hr) && cookie_ != nullptr;
  }
  MtaUsageGuard(const MtaUsageGuard&) = delete;
  MtaUsageGuard& operator=(const MtaUsageGuard&) = delete;
  MtaUsageGuard(MtaUsageGuard&& other) noexcept
      : cookie_(other.cookie_), ok_(other.ok_) {
    other.cookie_ = nullptr;
    other.ok_ = false;
  }
  MtaUsageGuard& operator=(MtaUsageGuard&& other) noexcept {
    if (this != &other) {
      Reset();
      cookie_ = other.cookie_;
      ok_ = other.ok_;
      other.cookie_ = nullptr;
      other.ok_ = false;
    }
    return *this;
  }
  ~MtaUsageGuard() noexcept { Reset(); }

  void Reset() noexcept {
    if (cookie_) {
      ::CoDecrementMTAUsage(cookie_);
      cookie_ = nullptr;
    }
    ok_ = false;
  }
  bool Ok() const noexcept { return ok_; }

 private:
  CO_MTA_USAGE_COOKIE cookie_ = nullptr;
  bool ok_ = false;
};

class ThreadComScope {
 public:
  explicit ThreadComScope(DWORD coinit = COINIT_MULTITHREADED) noexcept {
    HRESULT hr = ::CoInitializeEx(nullptr, coinit);
    should_uninit_ = (hr == S_OK || hr == S_FALSE);
    ok_ = should_uninit_ || hr == RPC_E_CHANGED_MODE;
  }
  ~ThreadComScope() noexcept {
    if (should_uninit_) {
      ::CoUninitialize();
    }
  }
  ThreadComScope(const ThreadComScope&) = delete;
  ThreadComScope& operator=(const ThreadComScope&) = delete;
  bool Ok() const noexcept { return ok_; }

 private:
  bool ok_ = false;
  bool should_uninit_ = false;
};

void setLastError(std::string_view msg);
std::string getLastError();

inline std::string formatHr(const char* prefix, HRESULT hr) {
  char buf[192];
  std::snprintf(buf, sizeof(buf), "%s (hr=0x%08lX)", prefix, static_cast<unsigned long>(hr));
  return std::string(buf);
}

inline std::wstring utf8ToWide(std::string_view utf8) {
  if (utf8.empty()) return {};
  int needed = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) return {};
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), wide.data(), needed);
  return wide;
}

inline std::string wideToUtf8(std::wstring_view wide) {
  if (wide.empty()) return {};
  int needed = ::WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
  if (needed <= 0) return {};
  std::string utf8(static_cast<size_t>(needed), '\0');
  ::WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), utf8.data(), needed, nullptr, nullptr);
  return utf8;
}

inline void copyTruncatedUtf8(char* dst, size_t cap, std::string_view src) noexcept {
  if (!dst || cap == 0) return;
  const size_t n = src.size() < (cap - 1) ? src.size() : (cap - 1);
  if (n > 0) std::memcpy(dst, src.data(), n);
  dst[n] = '\0';
}

}  // namespace ainet::detail
