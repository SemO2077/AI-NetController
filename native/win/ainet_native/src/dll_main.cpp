#include "ainet_native.h"
#include "com_raii.hpp"

#include <algorithm>
#include <cstring>
#include <string>

namespace ainet::detail {

namespace {
thread_local std::string g_lastError;
}  // namespace

void setLastError(std::string_view msg) {
  g_lastError.assign(msg.data(), msg.size());
}

std::string getLastError() {
  return g_lastError;
}

}  // namespace ainet::detail

extern "C" {

AINET_API uint32_t AINET_CALL ainet_abi_version(void) {
  return AINET_ABI_VERSION;
}

AINET_API int32_t AINET_CALL ainet_get_last_error(char* out_utf8, int32_t capacity) {
  const std::string err = ainet::detail::getLastError();
  if (!out_utf8 || capacity <= 0) {
    return static_cast<int32_t>(err.size());
  }
  const size_t cap = static_cast<size_t>(capacity);
  const size_t n = std::min(err.size(), cap - 1);
  if (n > 0) {
    std::memcpy(out_utf8, err.data(), n);
  }
  out_utf8[n] = '\0';
  return static_cast<int32_t>(err.size());
}

}  // extern "C"

BOOL APIENTRY DllMain(HMODULE /*hModule*/, DWORD ul_reason_for_call, LPVOID /*lpReserved*/) {
  switch (ul_reason_for_call) {
    case DLL_PROCESS_ATTACH:
    case DLL_THREAD_ATTACH:
    case DLL_THREAD_DETACH:
    case DLL_PROCESS_DETACH:
      break;
  }
  return TRUE;
}
