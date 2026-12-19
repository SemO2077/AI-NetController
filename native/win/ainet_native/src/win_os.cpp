#include "ainet_native.h"
#include "com_raii.hpp"
#include "pipeline_helpers.hpp"

#include <initguid.h>
#include <knownfolders.h>
#include <propkey.h>
#include <propvarutil.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wincrypt.h>

#include <algorithm>
#include <atomic>
#include <climits>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace fs = std::filesystem;

namespace {

using ainet::detail::ComPtr;
using ainet::detail::CoTaskMemGuard;
using ainet::detail::HandleGuard;
using ainet::detail::ThreadComScope;
using ainet::detail::formatHr;
using ainet::detail::setLastError;
using ainet::detail::utf8ToWide;
using ainet::detail::wideToUtf8;

constexpr char kDpapiPrefix[] = "dpapi_v1:";
constexpr char kDpapiEntropy[] = "AI_NetController_Config_DPAPI_v1";  // 32 bytes
constexpr wchar_t kDefaultAumid[] = L"AINetController.HostAgent.Daemon";
constexpr wchar_t kAppNameW[] = L"AI NetController";
constexpr wchar_t kRegRunKeyW[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kRegUninstallKeyW[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\AI_NetController";
constexpr wchar_t kRegAppPathsKeyW[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\App Paths\\AI_NetController_HostAgent.exe";
constexpr uint64_t kDefaultJobMemLimit = 256ULL * 1024ULL * 1024ULL;

// --------------------------------------------------------------------------
// SendInput Helpers
// --------------------------------------------------------------------------
void virtualDesktopCoords(int32_t x, int32_t y, int32_t isNormalized, LONG& outNx, LONG& outNy) {
  if (isNormalized) {
    outNx = std::clamp<LONG>(x, 0, 65535);
    outNy = std::clamp<LONG>(y, 0, 65535);
    return;
  }
  const int vx = ::GetSystemMetrics(SM_XVIRTUALSCREEN);
  const int vy = ::GetSystemMetrics(SM_YVIRTUALSCREEN);
  int vw = ::GetSystemMetrics(SM_CXVIRTUALSCREEN);
  int vh = ::GetSystemMetrics(SM_CYVIRTUALSCREEN);
  if (vw <= 0) vw = std::max(1, ::GetSystemMetrics(SM_CXSCREEN));
  if (vh <= 0) vh = std::max(1, ::GetSystemMetrics(SM_CYSCREEN));

  ainet::detail::computeVirtualDesktopCoords(
      x, y, vx, vy, vw, vh, isNormalized, outNx, outNy);
}

void mouseButtonFlags(int32_t button, DWORD& downFlag, DWORD& upFlag, DWORD& mouseData) {
  mouseData = 0;
  switch (button) {
    case AINET_BTN_RIGHT:
      downFlag = MOUSEEVENTF_RIGHTDOWN;
      upFlag = MOUSEEVENTF_RIGHTUP;
      break;
    case AINET_BTN_MIDDLE:
      downFlag = MOUSEEVENTF_MIDDLEDOWN;
      upFlag = MOUSEEVENTF_MIDDLEUP;
      break;
    case AINET_BTN_X1:
      downFlag = MOUSEEVENTF_XDOWN;
      upFlag = MOUSEEVENTF_XUP;
      mouseData = XBUTTON1;
      break;
    case AINET_BTN_X2:
      downFlag = MOUSEEVENTF_XDOWN;
      upFlag = MOUSEEVENTF_XUP;
      mouseData = XBUTTON2;
      break;
    case AINET_BTN_LEFT:
    default:
      downFlag = MOUSEEVENTF_LEFTDOWN;
      upFlag = MOUSEEVENTF_LEFTUP;
      break;
  }
}

std::once_flag g_touchInitOnce;
bool g_touchInitOk = false;

void initTouchOnce() {
  std::call_once(g_touchInitOnce, []() {
    g_touchInitOk = (::InitializeTouchInjection(10, TOUCH_FEEDBACK_DEFAULT) != FALSE);
  });
}

// --------------------------------------------------------------------------
// Echo-Free Clipboard State & Message-Only Listener
// --------------------------------------------------------------------------
std::atomic<uint32_t> g_lastSelfClipboardSeq{0};
std::atomic<bool> g_hasSelfClipboardSeq{false};

bool openClipboardWithRetry() {
  for (int attempt = 0; attempt < 6; ++attempt) {
    if (::OpenClipboard(nullptr)) return true;
    ::Sleep(10 + attempt * 5);
  }
  return false;
}

int32_t readClipboardTextInternal(char* outUtf8, int32_t capacity, int32_t* outLen, uint32_t* outSeq) {
  if (outSeq) *outSeq = ::GetClipboardSequenceNumber();
  if (outLen) *outLen = 0;

  if (!::IsClipboardFormatAvailable(CF_UNICODETEXT)) {
    if (outUtf8 && capacity > 0) outUtf8[0] = '\0';
    return AINET_OK;
  }
  if (!openClipboardWithRetry()) {
    setLastError("OpenClipboard failed after retries");
    return AINET_ERR_OS_FAILED;
  }

  struct ClipCloser {
    ~ClipCloser() { ::CloseClipboard(); }
  } closer;

  if (outSeq) *outSeq = ::GetClipboardSequenceNumber();
  HANDLE hData = ::GetClipboardData(CF_UNICODETEXT);
  if (!hData) {
    if (outUtf8 && capacity > 0) outUtf8[0] = '\0';
    return AINET_OK;
  }

  const SIZE_T byteSize = ::GlobalSize(hData);
  if (byteSize < sizeof(wchar_t)) {
    if (outUtf8 && capacity > 0) outUtf8[0] = '\0';
    return AINET_OK;
  }

  const auto* wptr = static_cast<const wchar_t*>(::GlobalLock(hData));
  if (!wptr) return AINET_ERR_OS_FAILED;

  const size_t maxWchars = byteSize / sizeof(wchar_t);
  size_t lenW = 0;
  while (lenW < maxWchars && wptr[lenW] != L'\0') ++lenW;
  const std::string utf8 = wideToUtf8(std::wstring_view(wptr, lenW));
  ::GlobalUnlock(hData);

  if (outLen) *outLen = static_cast<int32_t>(utf8.size());
  if (!outUtf8 || capacity <= 0) return AINET_ERR_BUFFER_TOO_SMALL;
  if (static_cast<size_t>(capacity) <= utf8.size()) {
    const size_t n = static_cast<size_t>(capacity - 1);
    if (n > 0) std::memcpy(outUtf8, utf8.data(), n);
    outUtf8[n] = '\0';
    return AINET_ERR_BUFFER_TOO_SMALL;
  }
  if (!utf8.empty()) std::memcpy(outUtf8, utf8.data(), utf8.size());
  outUtf8[utf8.size()] = '\0';
  return AINET_OK;
}

struct WorkerStartupSync {
  HandleGuard ready_ev;
  std::atomic<bool> ok{false};
  std::atomic<bool> aborted{false};
};

struct ClipboardWatcherState {
  std::mutex mu;
  std::thread worker;
  HWND hwnd = nullptr;
  AinetClipboardCallback callback = nullptr;
  void* user_data = nullptr;
  bool running = false;
  uint64_t generation = 0;
  std::vector<char> scratch;
} g_clipWatch;

LRESULT CALLBACK clipWatchWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
  if (msg == WM_CLIPBOARDUPDATE) {
    const uint32_t seq = ::GetClipboardSequenceNumber();
    if (ainet_clipboard_is_echo(seq)) {
      return 0;
    }
    AinetClipboardCallback cb = nullptr;
    void* ud = nullptr;
    {
      std::lock_guard<std::mutex> lk(g_clipWatch.mu);
      cb = g_clipWatch.callback;
      ud = g_clipWatch.user_data;
    }
    if (cb) {
      int32_t needed = 0;
      uint32_t readSeq = seq;
      if (g_clipWatch.scratch.size() < 4096) g_clipWatch.scratch.resize(4096);
      int32_t st = readClipboardTextInternal(
          g_clipWatch.scratch.data(), static_cast<int32_t>(g_clipWatch.scratch.size()), &needed, &readSeq);
      if (st == AINET_ERR_BUFFER_TOO_SMALL && needed > 0) {
        g_clipWatch.scratch.resize(static_cast<size_t>(needed) + 1);
        st = readClipboardTextInternal(
            g_clipWatch.scratch.data(), static_cast<int32_t>(g_clipWatch.scratch.size()), &needed, &readSeq);
      }
      if (st == AINET_OK && !ainet_clipboard_is_echo(readSeq)) {
        cb(g_clipWatch.scratch.data(), readSeq, ud);
      }
    }
    return 0;
  }
  if (msg == WM_DESTROY) {
    ::RemoveClipboardFormatListener(hwnd);
    ::PostQuitMessage(0);
    return 0;
  }
  return ::DefWindowProcW(hwnd, msg, wParam, lParam);
}

// --------------------------------------------------------------------------
// Native Windows System Tray State & Icon Synthesis
// --------------------------------------------------------------------------
constexpr UINT WM_TRAY_CALLBACK = WM_USER + 42;
constexpr UINT WM_TRAY_UPDATE = WM_APP + 1;

struct TrayState {
  std::mutex mu;
  std::thread worker;
  HWND hwnd = nullptr;
  HICON hicon = nullptr;
  bool owns_icon = false;
  bool running = false;
  uint64_t generation = 0;
  std::wstring tooltip = L"AI NetController";
  std::wstring icon_path;
  int32_t is_paused = 0;
  int32_t is_view_only = 0;
  AinetTrayMenuCallback callback = nullptr;
  void* user_data = nullptr;
} g_tray;

HICON createCyberOrbIcon() {
  constexpr int kSize = 32;
  BITMAPV5HEADER bi{};
  bi.bV5Size = sizeof(BITMAPV5HEADER);
  bi.bV5Width = kSize;
  bi.bV5Height = -kSize;  // top-down
  bi.bV5Planes = 1;
  bi.bV5BitCount = 32;
  bi.bV5Compression = BI_BITFIELDS;
  bi.bV5RedMask = 0x00FF0000;
  bi.bV5GreenMask = 0x0000FF00;
  bi.bV5BlueMask = 0x000000FF;
  bi.bV5AlphaMask = 0xFF000000;

  void* bits = nullptr;
  HDC hdc = ::GetDC(nullptr);
  HBITMAP hColor = ::CreateDIBSection(
      hdc, reinterpret_cast<BITMAPINFO*>(&bi), DIB_RGB_COLORS, &bits, nullptr, 0);
  ::ReleaseDC(nullptr, hdc);
  if (!hColor || !bits) {
    if (hColor) ::DeleteObject(hColor);
    return ::LoadIconW(nullptr, IDI_APPLICATION);
  }

  auto* px = static_cast<uint32_t*>(bits);
  const float cx = (kSize - 1) * 0.5f;
  const float cy = (kSize - 1) * 0.5f;
  for (int y = 0; y < kSize; ++y) {
    for (int x = 0; x < kSize; ++x) {
      const float dx = static_cast<float>(x) - cx;
      const float dy = static_cast<float>(y) - cy;
      const float r = std::sqrt(dx * dx + dy * dy);
      uint32_t argb = 0x00000000;
      if (r <= 14.5f && r >= 12.2f) {
        argb = 0xFF00F0FF;  // Cyan neon outer ring
      } else if (r < 12.2f && r >= 6.5f) {
        argb = 0xFF0A1628;  // Deep space navy fill
      } else if (r < 6.5f) {
        argb = 0xFF00FF9D;  // Emerald core
      }
      px[y * kSize + x] = argb;
    }
  }

  HBITMAP hMask = ::CreateBitmap(kSize, kSize, 1, 1, nullptr);
  ICONINFO ii{};
  ii.fIcon = TRUE;
  ii.hbmMask = hMask;
  ii.hbmColor = hColor;
  HICON hIcon = ::CreateIconIndirect(&ii);
  ::DeleteObject(hColor);
  if (hMask) ::DeleteObject(hMask);
  return hIcon ? hIcon : ::LoadIconW(nullptr, IDI_APPLICATION);
}

void applyTrayNotifyUpdate(HWND hwnd, bool isAdd) {
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = 1;
  nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  nid.uCallbackMessage = WM_TRAY_CALLBACK;
  {
    std::lock_guard<std::mutex> lk(g_tray.mu);
    nid.hIcon = g_tray.hicon;
    const size_t n = std::min<size_t>(g_tray.tooltip.size(), 127);
    if (n > 0) std::wmemcpy(nid.szTip, g_tray.tooltip.data(), n);
    nid.szTip[n] = L'\0';
  }
  ::Shell_NotifyIconW(isAdd ? NIM_ADD : NIM_MODIFY, &nid);
  if (isAdd) {
    nid.uVersion = NOTIFYICON_VERSION_4;
    ::Shell_NotifyIconW(NIM_SETVERSION, &nid);
  }
}

void showTrayContextMenu(HWND hwnd) {
  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;

  int32_t paused = 0;
  int32_t viewOnly = 0;
  {
    std::lock_guard<std::mutex> lk(g_tray.mu);
    paused = g_tray.is_paused;
    viewOnly = g_tray.is_view_only;
  }

  ::AppendMenuW(menu, MF_STRING, AINET_TRAY_CMD_OPEN, L"Open Control Center");
  ::AppendMenuW(menu, MF_STRING, AINET_TRAY_CMD_COPY_ENDPOINT, L"Copy Endpoint URI");
  ::AppendMenuW(menu, MF_STRING, AINET_TRAY_CMD_COPY_PIN, L"Copy Pairing PIN");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING | (paused ? MF_CHECKED : MF_UNCHECKED),
                AINET_TRAY_CMD_TOGGLE_PAUSE, paused ? L"Resume Daemon" : L"Pause Daemon");
  ::AppendMenuW(menu, MF_STRING | (viewOnly ? MF_CHECKED : MF_UNCHECKED),
                AINET_TRAY_CMD_TOGGLE_VIEW, L"View-Only Mode");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, AINET_TRAY_CMD_EXIT, L"Exit");

  POINT pt{};
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(hwnd);
  const BOOL cmd = ::TrackPopupMenuEx(
      menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, pt.x, pt.y, hwnd, nullptr);
  ::PostMessageW(hwnd, WM_NULL, 0, 0);
  ::DestroyMenu(menu);

  if (cmd > 0) {
    AinetTrayMenuCallback cb = nullptr;
    void* ud = nullptr;
    {
      std::lock_guard<std::mutex> lk(g_tray.mu);
      cb = g_tray.callback;
      ud = g_tray.user_data;
    }
    if (cb) cb(static_cast<int32_t>(cmd), ud);
  }
}

LRESULT CALLBACK trayWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
  switch (msg) {
    case WM_TRAY_CALLBACK: {
      const UINT ev = LOWORD(lParam);
      if (ev == WM_LBUTTONDBLCLK) {
        AinetTrayMenuCallback cb = nullptr;
        void* ud = nullptr;
        {
          std::lock_guard<std::mutex> lk(g_tray.mu);
          cb = g_tray.callback;
          ud = g_tray.user_data;
        }
        if (cb) cb(AINET_TRAY_CMD_OPEN, ud);
      } else if (ev == WM_RBUTTONUP || ev == WM_CONTEXTMENU) {
        showTrayContextMenu(hwnd);
      }
      return 0;
    }
    case WM_TRAY_UPDATE:
      applyTrayNotifyUpdate(hwnd, false);
      return 0;
    case WM_CLOSE: {
      NOTIFYICONDATAW nid{};
      nid.cbSize = sizeof(nid);
      nid.hWnd = hwnd;
      nid.uID = 1;
      ::Shell_NotifyIconW(NIM_DELETE, &nid);
      ::DestroyWindow(hwnd);
      return 0;
    }
    case WM_DESTROY:
      ::PostQuitMessage(0);
      return 0;
    default:
      return ::DefWindowProcW(hwnd, msg, wParam, lParam);
  }
}

// --------------------------------------------------------------------------
// COM Shortcut & Registry Helpers
// --------------------------------------------------------------------------
std::wstring resolveDesktopDir() {
  CoTaskMemGuard<WCHAR> known;
  if (SUCCEEDED(::SHGetKnownFolderPath(FOLDERID_Desktop, 0, nullptr, known.Put())) && known.Get()) {
    return std::wstring(known.Get());
  }
  wchar_t buf[MAX_PATH]{};
  if (::GetEnvironmentVariableW(L"USERPROFILE", buf, MAX_PATH) > 0) {
    return (fs::path(buf) / L"Desktop").wstring();
  }
  return {};
}

std::wstring resolveStartMenuProgramsDir() {
  CoTaskMemGuard<WCHAR> known;
  if (SUCCEEDED(::SHGetKnownFolderPath(FOLDERID_Programs, 0, nullptr, known.Put())) && known.Get()) {
    return std::wstring(known.Get());
  }
  wchar_t buf[MAX_PATH]{};
  if (::GetEnvironmentVariableW(L"APPDATA", buf, MAX_PATH) > 0) {
    return (fs::path(buf) / L"Microsoft" / L"Windows" / L"Start Menu" / L"Programs").wstring();
  }
  return {};
}

bool createComShortcut(
    const std::wstring& targetExe,
    const std::wstring& lnkPath,
    const std::wstring& args,
    const std::wstring& desc,
    const std::wstring& iconPath,
    const std::wstring& aumid) {
  std::error_code ec;
  fs::create_directories(fs::path(lnkPath).parent_path(), ec);

  ComPtr<IShellLinkW> sl;
  HRESULT hr = ::CoCreateInstance(
      CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
      __uuidof(IShellLinkW), sl.ReleaseAndGetVoidAddressOf());
  if (FAILED(hr) || !sl) return false;

  sl->SetPath(targetExe.c_str());
  if (!args.empty()) sl->SetArguments(args.c_str());
  const std::wstring workDir = fs::path(targetExe).parent_path().wstring();
  if (!workDir.empty()) sl->SetWorkingDirectory(workDir.c_str());
  if (!desc.empty()) sl->SetDescription(desc.substr(0, 255).c_str());
  const std::wstring& ico = (!iconPath.empty() && fs::exists(iconPath, ec)) ? iconPath : targetExe;
  sl->SetIconLocation(ico.c_str(), 0);
  sl->SetShowCmd(SW_SHOWNORMAL);

  if (!aumid.empty()) {
    ComPtr<IPropertyStore> ps;
    if (SUCCEEDED(sl.As(&ps)) && ps) {
      PROPVARIANT pv{};
      ::PropVariantInit(&pv);
      if (SUCCEEDED(::InitPropVariantFromString(aumid.c_str(), &pv))) {
        ps->SetValue(PKEY_AppUserModel_ID, pv);
        ps->Commit();
        ::PropVariantClear(&pv);
      }
    }
  }

  ComPtr<IPersistFile> pf;
  hr = sl.As(&pf);
  if (FAILED(hr) || !pf) return false;
  hr = pf->Save(lnkPath.c_str(), TRUE);
  return SUCCEEDED(hr);
}

bool setRegString(HKEY root, const wchar_t* subkey, const wchar_t* name, const std::wstring& val) {
  HKEY hKey = nullptr;
  if (::RegCreateKeyExW(root, subkey, 0, nullptr, 0, KEY_SET_VALUE, nullptr, &hKey, nullptr) != ERROR_SUCCESS) {
    return false;
  }
  const DWORD bytes = static_cast<DWORD>((val.size() + 1) * sizeof(wchar_t));
  const LSTATUS st = ::RegSetValueExW(
      hKey, name, 0, REG_SZ, reinterpret_cast<const BYTE*>(val.c_str()), bytes);
  ::RegCloseKey(hKey);
  return st == ERROR_SUCCESS;
}

bool setRegDword(HKEY root, const wchar_t* subkey, const wchar_t* name, DWORD val) {
  HKEY hKey = nullptr;
  if (::RegCreateKeyExW(root, subkey, 0, nullptr, 0, KEY_SET_VALUE, nullptr, &hKey, nullptr) != ERROR_SUCCESS) {
    return false;
  }
  const LSTATUS st = ::RegSetValueExW(
      hKey, name, 0, REG_DWORD, reinterpret_cast<const BYTE*>(&val), sizeof(val));
  ::RegCloseKey(hKey);
  return st == ERROR_SUCCESS;
}

}  // namespace

struct AinetJobObject {
  HandleGuard handle;
};

extern "C" {

// --------------------------------------------------------------------------
// Input Injection
// --------------------------------------------------------------------------
AINET_API int32_t AINET_CALL ainet_send_mouse(const AinetMouseInput* input) {
  if (!input) return AINET_ERR_INVALID_ARG;

  INPUT events[5]{};
  UINT count = 0;

  auto pushAbsMove = [&](int32_t x, int32_t y, int32_t isNorm, DWORD extraFlags) {
    LONG nx = 0, ny = 0;
    virtualDesktopCoords(x, y, isNorm, nx, ny);
    events[count].type = INPUT_MOUSE;
    events[count].mi.dx = nx;
    events[count].mi.dy = ny;
    events[count].mi.dwFlags =
        MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | extraFlags;
    ++count;
  };

  const bool hasCoords = (input->x != INT32_MIN && input->y != INT32_MIN);

  switch (input->action) {
    case AINET_MOUSE_MOVE_ABS:
      pushAbsMove(input->x, input->y, input->is_normalized, 0);
      break;
    case AINET_MOUSE_MOVE_REL:
      events[0].type = INPUT_MOUSE;
      events[0].mi.dx = input->x;
      events[0].mi.dy = input->y;
      events[0].mi.dwFlags = MOUSEEVENTF_MOVE;
      count = 1;
      break;
    case AINET_MOUSE_DOWN:
    case AINET_MOUSE_UP: {
      DWORD downF = 0, upF = 0, mData = 0;
      mouseButtonFlags(input->button, downF, upF, mData);
      const DWORD flag = (input->action == AINET_MOUSE_DOWN) ? downF : upF;
      if (hasCoords) {
        pushAbsMove(input->x, input->y, input->is_normalized, flag);
        events[0].mi.mouseData = mData;
      } else {
        events[0].type = INPUT_MOUSE;
        events[0].mi.dwFlags = flag;
        events[0].mi.mouseData = mData;
        count = 1;
      }
      break;
    }
    case AINET_MOUSE_CLICK:
    case AINET_MOUSE_DBLCLICK: {
      DWORD downF = 0, upF = 0, mData = 0;
      mouseButtonFlags(input->button, downF, upF, mData);
      if (hasCoords) {
        pushAbsMove(input->x, input->y, input->is_normalized, 0);
      }
      events[count].type = INPUT_MOUSE;
      events[count].mi.dwFlags = downF;
      events[count].mi.mouseData = mData;
      ++count;
      events[count].type = INPUT_MOUSE;
      events[count].mi.dwFlags = upF;
      events[count].mi.mouseData = mData;
      ++count;
      if (input->action == AINET_MOUSE_DBLCLICK) {
        events[count].type = INPUT_MOUSE;
        events[count].mi.dwFlags = downF;
        events[count].mi.mouseData = mData;
        ++count;
        events[count].type = INPUT_MOUSE;
        events[count].mi.dwFlags = upF;
        events[count].mi.mouseData = mData;
        ++count;
      }
      break;
    }
    case AINET_MOUSE_WHEEL:
    case AINET_MOUSE_HWHEEL:
      if (hasCoords) {
        pushAbsMove(input->x, input->y, input->is_normalized, 0);
      }
      events[count].type = INPUT_MOUSE;
      events[count].mi.dwFlags =
          (input->action == AINET_MOUSE_HWHEEL) ? MOUSEEVENTF_HWHEEL : MOUSEEVENTF_WHEEL;
      events[count].mi.mouseData = static_cast<DWORD>(input->wheel_delta);
      ++count;
      break;
    default:
      return AINET_ERR_INVALID_ARG;
  }

  if (count == 0) return AINET_OK;
  const UINT sent = ::SendInput(count, events, sizeof(INPUT));
  return (sent == count) ? AINET_OK : AINET_ERR_OS_FAILED;
}

AINET_API int32_t AINET_CALL ainet_send_key(const AinetKeyInput* input) {
  if (!input) return AINET_ERR_INVALID_ARG;

  if (input->action == AINET_KEY_UNICODE) {
    if (!input->utf8_text || input->utf8_text[0] == '\0') return AINET_OK;
    const std::wstring wide = utf8ToWide(input->utf8_text);
    std::vector<INPUT> events;
    events.reserve(wide.size() * 2);
    for (wchar_t ch : wide) {
      if (ch == L'\n') {
        INPUT dn{};
        dn.type = INPUT_KEYBOARD;
        dn.ki.wVk = VK_RETURN;
        INPUT up = dn;
        up.ki.dwFlags = KEYEVENTF_KEYUP;
        events.push_back(dn);
        events.push_back(up);
      } else {
        INPUT dn{};
        dn.type = INPUT_KEYBOARD;
        dn.ki.wScan = static_cast<WORD>(ch);
        dn.ki.dwFlags = KEYEVENTF_UNICODE;
        INPUT up = dn;
        up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
        events.push_back(dn);
        events.push_back(up);
      }
    }
    if (events.empty()) return AINET_OK;
    const UINT sent = ::SendInput(
        static_cast<UINT>(events.size()), events.data(), sizeof(INPUT));
    return (sent == events.size()) ? AINET_OK : AINET_ERR_OS_FAILED;
  }

  DWORD baseFlags = 0;
  if (input->extended) baseFlags |= KEYEVENTF_EXTENDEDKEY;
  if (input->vk == 0 && input->scancode != 0) baseFlags |= KEYEVENTF_SCANCODE;

  INPUT events[2]{};
  UINT count = 0;
  if (input->action == AINET_KEY_DOWN || input->action == AINET_KEY_PRESS) {
    events[count].type = INPUT_KEYBOARD;
    events[count].ki.wVk = input->vk;
    events[count].ki.wScan = input->scancode;
    events[count].ki.dwFlags = baseFlags;
    ++count;
  }
  if (input->action == AINET_KEY_UP || input->action == AINET_KEY_PRESS) {
    events[count].type = INPUT_KEYBOARD;
    events[count].ki.wVk = input->vk;
    events[count].ki.wScan = input->scancode;
    events[count].ki.dwFlags = baseFlags | KEYEVENTF_KEYUP;
    ++count;
  }
  if (count == 0) return AINET_ERR_INVALID_ARG;
  const UINT sent = ::SendInput(count, events, sizeof(INPUT));
  return (sent == count) ? AINET_OK : AINET_ERR_OS_FAILED;
}

AINET_API int32_t AINET_CALL ainet_send_touch(const AinetTouchPoint* points, int32_t count) {
  if (!points || count <= 0 || count > 10) return AINET_ERR_INVALID_ARG;
  initTouchOnce();
  if (!g_touchInitOk) return AINET_ERR_NOT_SUPPORTED;

  POINTER_TOUCH_INFO contacts[10]{};
  for (int32_t i = 0; i < count; ++i) {
    auto& c = contacts[static_cast<size_t>(i)];
    c.pointerInfo.pointerType = PT_TOUCH;
    c.pointerInfo.pointerId = points[i].id;
    c.pointerInfo.ptPixelLocation.x = points[i].x;
    c.pointerInfo.ptPixelLocation.y = points[i].y;

    POINTER_FLAGS pf = POINTER_FLAG_NONE;
    if (points[i].flags & AINET_TOUCH_DOWN) {
      pf |= POINTER_FLAG_DOWN | POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT;
    } else if (points[i].flags & AINET_TOUCH_UPDATE) {
      pf |= POINTER_FLAG_UPDATE | POINTER_FLAG_INRANGE | POINTER_FLAG_INCONTACT;
    } else if (points[i].flags & AINET_TOUCH_UP) {
      pf |= POINTER_FLAG_UP;
    }
    if (points[i].flags & AINET_TOUCH_CANCEL) {
      pf |= POINTER_FLAG_CANCELED | POINTER_FLAG_UP;
    }
    c.pointerInfo.pointerFlags = pf;
    c.touchFlags = TOUCH_FLAG_NONE;
    c.touchMask = TOUCH_MASK_CONTACTAREA | TOUCH_MASK_PRESSURE;
    const int32_t rad = static_cast<int32_t>(points[i].radius_px > 0 ? points[i].radius_px : 4);
    c.rcContact = {points[i].x - rad, points[i].y - rad, points[i].x + rad, points[i].y + rad};
    c.pressure = std::clamp<UINT32>(points[i].pressure > 0 ? points[i].pressure : 512, 1, 1024);
  }
  return ::InjectTouchInput(static_cast<UINT32>(count), contacts)
             ? AINET_OK
             : AINET_ERR_OS_FAILED;
}

// --------------------------------------------------------------------------
// Echo-Free Clipboard
// --------------------------------------------------------------------------
AINET_API int32_t AINET_CALL ainet_clipboard_get(
    char* out_utf8,
    int32_t capacity,
    int32_t* out_len,
    uint32_t* out_seq) {
  return readClipboardTextInternal(out_utf8, capacity, out_len, out_seq);
}

AINET_API int32_t AINET_CALL ainet_clipboard_set(
    const char* utf8_text,
    uint32_t* out_seq) {
  if (!utf8_text) return AINET_ERR_INVALID_ARG;
  const std::wstring wide = utf8ToWide(utf8_text);
  const size_t bytes = (wide.size() + 1) * sizeof(wchar_t);

  if (!openClipboardWithRetry()) {
    setLastError("OpenClipboard failed after retries");
    return AINET_ERR_OS_FAILED;
  }

  struct ClipCloser {
    ~ClipCloser() { ::CloseClipboard(); }
  } closer;

  if (!::EmptyClipboard()) return AINET_ERR_OS_FAILED;
  HGLOBAL hMem = ::GlobalAlloc(GMEM_MOVEABLE, bytes);
  if (!hMem) return AINET_ERR_OS_FAILED;

  void* locked = ::GlobalLock(hMem);
  if (!locked) {
    ::GlobalFree(hMem);
    return AINET_ERR_OS_FAILED;
  }
  std::memcpy(locked, wide.c_str(), bytes);
  ::GlobalUnlock(hMem);

  if (!::SetClipboardData(CF_UNICODETEXT, hMem)) {
    ::GlobalFree(hMem);
    return AINET_ERR_OS_FAILED;
  }

  const uint32_t seq = ::GetClipboardSequenceNumber();
  g_lastSelfClipboardSeq.store(seq, std::memory_order_release);
  g_hasSelfClipboardSeq.store(true, std::memory_order_release);
  if (out_seq) *out_seq = seq;
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_clipboard_is_echo(uint32_t seq) {
  if (!g_hasSelfClipboardSeq.load(std::memory_order_acquire)) return 0;
  return (g_lastSelfClipboardSeq.load(std::memory_order_acquire) == seq) ? 1 : 0;
}

AINET_API int32_t AINET_CALL ainet_clipboard_watch_start(
    AinetClipboardCallback callback,
    void* user_data) {
  if (!callback) return AINET_ERR_INVALID_ARG;
  ainet_clipboard_watch_stop();

  auto sync = std::make_shared<WorkerStartupSync>();
  sync->ready_ev.Reset(::CreateEventW(nullptr, TRUE, FALSE, nullptr));
  if (!sync->ready_ev) {
    return AINET_ERR_OS_FAILED;
  }

  uint64_t myGen = 0;
  {
    std::lock_guard<std::mutex> lk(g_clipWatch.mu);
    myGen = ++g_clipWatch.generation;
    g_clipWatch.callback = callback;
    g_clipWatch.user_data = user_data;
    g_clipWatch.running = true;
  }

  std::thread worker([sync, myGen]() {
    if (sync->aborted.load(std::memory_order_acquire)) {
      ::SetEvent(sync->ready_ev.Get());
      std::lock_guard<std::mutex> lk2(g_clipWatch.mu);
      if (g_clipWatch.generation == myGen) {
        g_clipWatch.hwnd = nullptr;
        g_clipWatch.running = false;
      }
      return;
    }

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = clipWatchWndProc;
    wc.hInstance = ::GetModuleHandleW(nullptr);
    wc.lpszClassName = L"AinetNativeClipWatchClass";
    ::RegisterClassExW(&wc);

    HWND hwnd = ::CreateWindowExW(
        0, wc.lpszClassName, L"", 0, 0, 0, 0, 0,
        HWND_MESSAGE, nullptr, wc.hInstance, nullptr);
    if (hwnd && !sync->aborted.load(std::memory_order_acquire) &&
        ::AddClipboardFormatListener(hwnd)) {
      bool stillCurrent = false;
      {
        std::lock_guard<std::mutex> lk2(g_clipWatch.mu);
        if (g_clipWatch.generation == myGen && !sync->aborted.load(std::memory_order_acquire)) {
          g_clipWatch.hwnd = hwnd;
          stillCurrent = true;
        }
      }
      if (stillCurrent) {
        sync->ok.store(true, std::memory_order_release);
        ::SetEvent(sync->ready_ev.Get());
        MSG msg{};
        while (::GetMessageW(&msg, nullptr, 0, 0) > 0) {
          ::TranslateMessage(&msg);
          ::DispatchMessageW(&msg);
        }
      } else {
        ::RemoveClipboardFormatListener(hwnd);
        ::DestroyWindow(hwnd);
        ::SetEvent(sync->ready_ev.Get());
      }
    } else {
      if (hwnd) ::DestroyWindow(hwnd);
      ::SetEvent(sync->ready_ev.Get());
    }
    std::lock_guard<std::mutex> lk2(g_clipWatch.mu);
    if (g_clipWatch.generation == myGen) {
      g_clipWatch.hwnd = nullptr;
      g_clipWatch.running = false;
    }
  });

  {
    std::lock_guard<std::mutex> lk(g_clipWatch.mu);
    g_clipWatch.worker = std::move(worker);
  }

  const DWORD waitRes = ::WaitForSingleObject(sync->ready_ev.Get(), 3000);
  if (waitRes != WAIT_OBJECT_0 || !sync->ok.load(std::memory_order_acquire)) {
    sync->aborted.store(true, std::memory_order_release);
    HWND hwnd = nullptr;
    std::thread prior;
    {
      std::lock_guard<std::mutex> lk(g_clipWatch.mu);
      if (g_clipWatch.generation == myGen) {
        ++g_clipWatch.generation;
        hwnd = g_clipWatch.hwnd;
        g_clipWatch.hwnd = nullptr;
        g_clipWatch.callback = nullptr;
        g_clipWatch.user_data = nullptr;
        g_clipWatch.running = false;
        prior = std::move(g_clipWatch.worker);
      }
    }
    if (hwnd) {
      ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
    }
    if (prior.joinable()) {
      if (waitRes == WAIT_TIMEOUT) {
        prior.detach();
      } else {
        prior.join();
      }
    }
    return AINET_ERR_INIT_FAILED;
  }
  return AINET_OK;
}

AINET_API void AINET_CALL ainet_clipboard_watch_stop(void) {
  HWND hwnd = nullptr;
  std::thread prior;
  {
    std::lock_guard<std::mutex> lk(g_clipWatch.mu);
    ++g_clipWatch.generation;
    hwnd = g_clipWatch.hwnd;
    g_clipWatch.hwnd = nullptr;
    g_clipWatch.callback = nullptr;
    g_clipWatch.user_data = nullptr;
    g_clipWatch.running = false;
    prior = std::move(g_clipWatch.worker);
  }
  if (hwnd) {
    ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
  }
  if (prior.joinable()) {
    prior.join();
  }
}

// --------------------------------------------------------------------------
// DPAPI (`dpapi_v1:` + entropy `AI_NetController_Config_DPAPI_v1`)
// --------------------------------------------------------------------------
AINET_API int32_t AINET_CALL ainet_dpapi_seal(
    const char* plaintext_utf8,
    char** out_sealed_ascii) {
  if (!plaintext_utf8 || !out_sealed_ascii) return AINET_ERR_INVALID_ARG;
  *out_sealed_ascii = nullptr;

  const size_t ptLen = std::strlen(plaintext_utf8);
  if (ptLen == 0 || std::strncmp(plaintext_utf8, kDpapiPrefix, sizeof(kDpapiPrefix) - 1) == 0) {
    auto* copy = static_cast<char*>(std::malloc(ptLen + 1));
    if (!copy) return AINET_ERR_OS_FAILED;
    std::memcpy(copy, plaintext_utf8, ptLen + 1);
    *out_sealed_ascii = copy;
    return AINET_OK;
  }

  DATA_BLOB inBlob{};
  inBlob.cbData = static_cast<DWORD>(ptLen);
  inBlob.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(plaintext_utf8));

  DATA_BLOB entropyBlob{};
  entropyBlob.cbData = static_cast<DWORD>(sizeof(kDpapiEntropy) - 1);
  entropyBlob.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(kDpapiEntropy));

  DATA_BLOB outBlob{};
  if (!::CryptProtectData(&inBlob, nullptr, &entropyBlob, nullptr, nullptr,
                          CRYPTPROTECT_UI_FORBIDDEN, &outBlob)) {
    setLastError("CryptProtectData failed");
    return AINET_ERR_OS_FAILED;
  }

  DWORD b64Len = 0;
  ::CryptBinaryToStringA(
      outBlob.pbData, outBlob.cbData, CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF, nullptr, &b64Len);
  if (b64Len == 0) {
    ::LocalFree(outBlob.pbData);
    return AINET_ERR_OS_FAILED;
  }

  constexpr size_t prefixLen = sizeof(kDpapiPrefix) - 1;
  auto* result = static_cast<char*>(std::malloc(prefixLen + b64Len));
  if (!result) {
    ::LocalFree(outBlob.pbData);
    return AINET_ERR_OS_FAILED;
  }
  std::memcpy(result, kDpapiPrefix, prefixLen);
  DWORD written = b64Len;
  const BOOL ok = ::CryptBinaryToStringA(
      outBlob.pbData, outBlob.cbData, CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF,
      result + prefixLen, &written);
  ::LocalFree(outBlob.pbData);
  if (!ok) {
    std::free(result);
    return AINET_ERR_OS_FAILED;
  }
  *out_sealed_ascii = result;
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_dpapi_unseal(
    const char* sealed_or_plain_utf8,
    char** out_plaintext_utf8) {
  if (!sealed_or_plain_utf8 || !out_plaintext_utf8) return AINET_ERR_INVALID_ARG;
  *out_plaintext_utf8 = nullptr;

  constexpr size_t prefixLen = sizeof(kDpapiPrefix) - 1;
  const size_t totalLen = std::strlen(sealed_or_plain_utf8);
  if (totalLen == 0) return AINET_ERR_INVALID_ARG;

  if (std::strncmp(sealed_or_plain_utf8, kDpapiPrefix, prefixLen) != 0) {
    auto* copy = static_cast<char*>(std::malloc(totalLen + 1));
    if (!copy) return AINET_ERR_OS_FAILED;
    std::memcpy(copy, sealed_or_plain_utf8, totalLen + 1);
    *out_plaintext_utf8 = copy;
    return AINET_OK;
  }

  const char* b64 = sealed_or_plain_utf8 + prefixLen;
  const DWORD b64Len = static_cast<DWORD>(totalLen - prefixLen);
  if (b64Len == 0) return AINET_ERR_INVALID_ARG;

  DWORD binLen = 0;
  if (!::CryptStringToBinaryA(b64, b64Len, CRYPT_STRING_BASE64, nullptr, &binLen, nullptr, nullptr) ||
      binLen == 0) {
    setLastError("DPAPI base64 decode failed");
    return AINET_ERR_INVALID_ARG;
  }
  std::vector<BYTE> encBuf(binLen);
  if (!::CryptStringToBinaryA(b64, b64Len, CRYPT_STRING_BASE64, encBuf.data(), &binLen, nullptr, nullptr)) {
    return AINET_ERR_INVALID_ARG;
  }

  DATA_BLOB inBlob{binLen, encBuf.data()};
  DATA_BLOB entropyBlob{
      static_cast<DWORD>(sizeof(kDpapiEntropy) - 1),
      reinterpret_cast<BYTE*>(const_cast<char*>(kDpapiEntropy))};
  DATA_BLOB outBlob{};
  if (!::CryptUnprotectData(&inBlob, nullptr, &entropyBlob, nullptr, nullptr,
                            CRYPTPROTECT_UI_FORBIDDEN, &outBlob)) {
    setLastError("CryptUnprotectData failed");
    return AINET_ERR_OS_FAILED;
  }

  auto* plain = static_cast<char*>(std::malloc(outBlob.cbData + 1));
  if (plain) {
    if (outBlob.cbData > 0) std::memcpy(plain, outBlob.pbData, outBlob.cbData);
    plain[outBlob.cbData] = '\0';
  }
  if (outBlob.pbData && outBlob.cbData > 0) {
    ::SecureZeroMemory(outBlob.pbData, outBlob.cbData);
  }
  ::LocalFree(outBlob.pbData);
  if (!plain) return AINET_ERR_OS_FAILED;

  *out_plaintext_utf8 = plain;
  return AINET_OK;
}

AINET_API void AINET_CALL ainet_dpapi_free(char* ptr) {
  if (!ptr) return;
  const size_t n = std::strlen(ptr);
  if (n > 0) ::SecureZeroMemory(ptr, n);
  std::free(ptr);
}

// --------------------------------------------------------------------------
// Windows Job Object & Sandboxed / Detached Process Execution
// --------------------------------------------------------------------------
AINET_API int32_t AINET_CALL ainet_job_create(
    uint64_t memory_limit_bytes,
    AinetJobObject** out_job) {
  if (!out_job) return AINET_ERR_INVALID_ARG;
  *out_job = nullptr;

  HandleGuard h(::CreateJobObjectW(nullptr, nullptr));
  if (!h) {
    setLastError("CreateJobObjectW failed");
    return AINET_ERR_OS_FAILED;
  }

  JOBOBJECT_EXTENDED_LIMIT_INFORMATION info{};
  info.BasicLimitInformation.LimitFlags =
      JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_BREAKAWAY_OK;
  const uint64_t cap = (memory_limit_bytes > 0) ? memory_limit_bytes : kDefaultJobMemLimit;
  info.BasicLimitInformation.LimitFlags |= JOB_OBJECT_LIMIT_JOB_MEMORY;
  info.JobMemoryLimit = static_cast<SIZE_T>(cap);

  if (!::SetInformationJobObject(
          h.Get(), JobObjectExtendedLimitInformation, &info, sizeof(info))) {
    setLastError("SetInformationJobObject failed");
    return AINET_ERR_OS_FAILED;
  }

  auto* job = new AinetJobObject();
  job->handle = std::move(h);
  *out_job = job;
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_job_assign_current(AinetJobObject* job) {
  if (!job || !job->handle) return AINET_ERR_INVALID_ARG;
  return ::AssignProcessToJobObject(job->handle.Get(), ::GetCurrentProcess())
             ? AINET_OK
             : AINET_ERR_OS_FAILED;
}

AINET_API int32_t AINET_CALL ainet_job_assign_pid(AinetJobObject* job, uint32_t pid) {
  if (!job || !job->handle || pid == 0) return AINET_ERR_INVALID_ARG;
  HandleGuard proc(::OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, FALSE, pid));
  if (!proc) return AINET_ERR_OS_FAILED;
  return ::AssignProcessToJobObject(job->handle.Get(), proc.Get())
             ? AINET_OK
             : AINET_ERR_OS_FAILED;
}

AINET_API void AINET_CALL ainet_job_destroy(AinetJobObject* job) {
  delete job;
}

AINET_API int32_t AINET_CALL ainet_exec_sandboxed(
    const AinetExecOptions* options,
    AinetExecResult* out_result) {
  if (!options || !out_result) return AINET_ERR_INVALID_ARG;
  std::memset(out_result, 0, sizeof(*out_result));
  if (!options->command_line_utf8 && !options->executable_utf8) return AINET_ERR_INVALID_ARG;

  AinetJobObject* rawJob = nullptr;
  const uint64_t memCap =
      options->memory_limit_bytes > 0 ? options->memory_limit_bytes : kDefaultJobMemLimit;
  if (ainet_job_create(memCap, &rawJob) != AINET_OK || !rawJob) {
    return AINET_ERR_OS_FAILED;
  }
  struct JobCleaner {
    AinetJobObject* j = nullptr;
    ~JobCleaner() { ainet_job_destroy(j); }
  } jobGuard{rawJob};

  SECURITY_ATTRIBUTES sa{sizeof(SECURITY_ATTRIBUTES), nullptr, TRUE};
  HANDLE outRead = nullptr, outWrite = nullptr;
  HANDLE errRead = nullptr, errWrite = nullptr;
  if (!::CreatePipe(&outRead, &outWrite, &sa, 0) ||
      !::CreatePipe(&errRead, &errWrite, &sa, 0)) {
    if (outRead) ::CloseHandle(outRead);
    if (outWrite) ::CloseHandle(outWrite);
    if (errRead) ::CloseHandle(errRead);
    if (errWrite) ::CloseHandle(errWrite);
    return AINET_ERR_OS_FAILED;
  }
  HandleGuard gOutRead(outRead), gOutWrite(outWrite), gErrRead(errRead), gErrWrite(errWrite);
  ::SetHandleInformation(gOutRead.Get(), HANDLE_FLAG_INHERIT, 0);
  ::SetHandleInformation(gErrRead.Get(), HANDLE_FLAG_INHERIT, 0);

  STARTUPINFOW si{};
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESTDHANDLES;
  si.hStdOutput = gOutWrite.Get();
  si.hStdError = gErrWrite.Get();
  si.hStdInput = nullptr;

  std::wstring exeW = options->executable_utf8 ? utf8ToWide(options->executable_utf8) : std::wstring{};
  std::wstring cmdW = options->command_line_utf8 ? utf8ToWide(options->command_line_utf8) : std::wstring{};
  std::wstring cwdW = options->working_dir_utf8 ? utf8ToWide(options->working_dir_utf8) : std::wstring{};

  DWORD createFlags = CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT;
  if (options->hide_window) createFlags |= CREATE_NO_WINDOW;

  PROCESS_INFORMATION pi{};
  BOOL created = ::CreateProcessW(
      exeW.empty() ? nullptr : exeW.c_str(),
      cmdW.empty() ? nullptr : cmdW.data(),
      nullptr,
      nullptr,
      TRUE,
      createFlags,
      nullptr,
      cwdW.empty() ? nullptr : cwdW.c_str(),
      &si,
      &pi);
  if (!created) {
    setLastError("CreateProcessW failed in ainet_exec_sandboxed");
    return AINET_ERR_OS_FAILED;
  }
  HandleGuard gProc(pi.hProcess), gThread(pi.hThread);
  gOutWrite.Reset();
  gErrWrite.Reset();

  if (!::AssignProcessToJobObject(rawJob->handle.Get(), gProc.Get())) {
    // Process might already belong to a parent job that forbids breakaway; still run safely if possible
    const DWORD err = ::GetLastError();
    if (err != ERROR_ACCESS_DENIED) {
      ::TerminateProcess(gProc.Get(), 1);
      return AINET_ERR_OS_FAILED;
    }
  }
  ::ResumeThread(gThread.Get());

  constexpr size_t kMaxCaptureBytes = 1024 * 1024;
  static constexpr char kTruncMarker[] = "\n[output truncated at 1 MiB]\n";
  std::string stdoutBuf, stderrBuf;
  auto drainPipe = [](HANDLE hPipe, std::string& dst) {
    char buf[4096];
    DWORD bytesRead = 0;
    bool truncated = false;
    while (::ReadFile(hPipe, buf, sizeof(buf), &bytesRead, nullptr) && bytesRead > 0) {
      if (dst.size() < kMaxCaptureBytes) {
        const size_t avail = kMaxCaptureBytes - dst.size();
        const size_t take = std::min<size_t>(avail, bytesRead);
        dst.append(buf, take);
        if (take < bytesRead && !truncated) {
          dst.append(kTruncMarker, sizeof(kTruncMarker) - 1);
          truncated = true;
        }
      } else if (!truncated) {
        dst.append(kTruncMarker, sizeof(kTruncMarker) - 1);
        truncated = true;
      }
    }
  };
  std::thread tOut(drainPipe, gOutRead.Get(), std::ref(stdoutBuf));
  std::thread tErr(drainPipe, gErrRead.Get(), std::ref(stderrBuf));

  const DWORD timeoutMs = (options->timeout_ms > 0) ? options->timeout_ms : 30000;
  const DWORD waitRes = ::WaitForSingleObject(gProc.Get(), timeoutMs);
  if (waitRes == WAIT_TIMEOUT) {
    out_result->timed_out = 1;
    ::TerminateJobObject(rawJob->handle.Get(), 1);
    ::TerminateProcess(gProc.Get(), 1);
    ::WaitForSingleObject(gProc.Get(), 1000);
    ::CancelSynchronousIo(static_cast<HANDLE>(tOut.native_handle()));
    ::CancelSynchronousIo(static_cast<HANDLE>(tErr.native_handle()));
  }

  DWORD exitCode = 1;
  ::GetExitCodeProcess(gProc.Get(), &exitCode);
  out_result->exit_code = exitCode;

  tOut.join();
  tErr.join();

  auto dupStr = [](const std::string& s, char*& outPtr, uint32_t& outLen) {
    outLen = static_cast<uint32_t>(s.size());
    outPtr = static_cast<char*>(std::malloc(s.size() + 1));
    if (outPtr) {
      if (!s.empty()) std::memcpy(outPtr, s.data(), s.size());
      outPtr[s.size()] = '\0';
    }
  };
  dupStr(stdoutBuf, out_result->stdout_utf8, out_result->stdout_len);
  dupStr(stderrBuf, out_result->stderr_utf8, out_result->stderr_len);

  return out_result->timed_out ? AINET_ERR_TIMEOUT : AINET_OK;
}

AINET_API void AINET_CALL ainet_exec_result_free(AinetExecResult* result) {
  if (!result) return;
  std::free(result->stdout_utf8);
  std::free(result->stderr_utf8);
  result->stdout_utf8 = nullptr;
  result->stderr_utf8 = nullptr;
  result->stdout_len = 0;
  result->stderr_len = 0;
}

AINET_API int32_t AINET_CALL ainet_spawn_detached(
    const char* executable_utf8,
    const char* arguments_utf8,
    const char* working_dir_utf8,
    uint32_t* out_pid) {
  if (!executable_utf8 || executable_utf8[0] == '\0') return AINET_ERR_INVALID_ARG;
  const std::wstring exeW = utf8ToWide(executable_utf8);
  const std::wstring argsW = arguments_utf8 ? utf8ToWide(arguments_utf8) : std::wstring{};
  const std::wstring cwdW = working_dir_utf8 ? utf8ToWide(working_dir_utf8) : std::wstring{};

  std::wstring cmdLine = L"\"" + exeW + L"\"";
  if (!argsW.empty()) {
    cmdLine += L" ";
    cmdLine += argsW;
  }

  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  DWORD flags = CREATE_NEW_PROCESS_GROUP | DETACHED_PROCESS | CREATE_UNICODE_ENVIRONMENT |
                CREATE_BREAKAWAY_FROM_JOB;
  BOOL ok = ::CreateProcessW(
      exeW.c_str(), cmdLine.data(), nullptr, nullptr, FALSE, flags, nullptr,
      cwdW.empty() ? nullptr : cwdW.c_str(), &si, &pi);
  if (!ok && ::GetLastError() == ERROR_ACCESS_DENIED) {
    flags &= ~static_cast<DWORD>(CREATE_BREAKAWAY_FROM_JOB);
    ok = ::CreateProcessW(
        exeW.c_str(), cmdLine.data(), nullptr, nullptr, FALSE, flags, nullptr,
        cwdW.empty() ? nullptr : cwdW.c_str(), &si, &pi);
  }
  if (!ok) {
    setLastError("CreateProcessW failed in ainet_spawn_detached");
    return AINET_ERR_OS_FAILED;
  }
  if (out_pid) *out_pid = pi.dwProcessId;
  ::CloseHandle(pi.hThread);
  ::CloseHandle(pi.hProcess);
  return AINET_OK;
}

// --------------------------------------------------------------------------
// Native Windows System Tray (Shell_NotifyIconW)
// --------------------------------------------------------------------------
AINET_API int32_t AINET_CALL ainet_tray_start(const AinetTrayConfig* config) {
  if (!config) return AINET_ERR_INVALID_ARG;
  ainet_tray_stop();

  auto sync = std::make_shared<WorkerStartupSync>();
  sync->ready_ev.Reset(::CreateEventW(nullptr, TRUE, FALSE, nullptr));
  if (!sync->ready_ev) {
    return AINET_ERR_OS_FAILED;
  }

  uint64_t myGen = 0;
  {
    std::lock_guard<std::mutex> lk(g_tray.mu);
    myGen = ++g_tray.generation;
    g_tray.tooltip = config->tooltip_utf8 ? utf8ToWide(config->tooltip_utf8) : L"AI NetController";
    g_tray.icon_path = config->icon_path_utf8 ? utf8ToWide(config->icon_path_utf8) : std::wstring{};
    g_tray.is_paused = config->is_paused;
    g_tray.is_view_only = config->is_view_only;
    g_tray.callback = config->callback;
    g_tray.user_data = config->user_data;
    g_tray.running = true;
  }

  std::thread worker([sync, myGen]() {
    if (sync->aborted.load(std::memory_order_acquire)) {
      ::SetEvent(sync->ready_ev.Get());
      std::lock_guard<std::mutex> lk(g_tray.mu);
      if (g_tray.generation == myGen) {
        g_tray.hwnd = nullptr;
        g_tray.running = false;
      }
      return;
    }

    ThreadComScope com(COINIT_APARTMENTTHREADED);
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = trayWndProc;
    wc.hInstance = ::GetModuleHandleW(nullptr);
    wc.lpszClassName = L"AinetNativeTrayWndClass";
    ::RegisterClassExW(&wc);

    HWND hwnd = ::CreateWindowExW(
        0, wc.lpszClassName, L"AI NetController Tray", 0, 0, 0, 0, 0,
        nullptr, nullptr, wc.hInstance, nullptr);
    if (hwnd && !sync->aborted.load(std::memory_order_acquire)) {
      bool stillCurrent = false;
      {
        std::lock_guard<std::mutex> lk(g_tray.mu);
        if (g_tray.generation == myGen && !sync->aborted.load(std::memory_order_acquire)) {
          g_tray.hwnd = hwnd;
          HICON loaded = nullptr;
          if (!g_tray.icon_path.empty()) {
            loaded = static_cast<HICON>(::LoadImageW(
                nullptr, g_tray.icon_path.c_str(), IMAGE_ICON, 32, 32, LR_LOADFROMFILE));
          }
          g_tray.hicon = loaded ? loaded : createCyberOrbIcon();
          g_tray.owns_icon = (g_tray.hicon != nullptr);
          stillCurrent = true;
        }
      }
      if (stillCurrent) {
        applyTrayNotifyUpdate(hwnd, true);
        sync->ok.store(true, std::memory_order_release);
        ::SetEvent(sync->ready_ev.Get());

        MSG msg{};
        while (::GetMessageW(&msg, nullptr, 0, 0) > 0) {
          ::TranslateMessage(&msg);
          ::DispatchMessageW(&msg);
        }
      } else {
        ::DestroyWindow(hwnd);
        ::SetEvent(sync->ready_ev.Get());
      }
    } else {
      if (hwnd) ::DestroyWindow(hwnd);
      ::SetEvent(sync->ready_ev.Get());
    }

    std::lock_guard<std::mutex> lk(g_tray.mu);
    if (g_tray.generation == myGen) {
      if (g_tray.owns_icon && g_tray.hicon) {
        ::DestroyIcon(g_tray.hicon);
      }
      g_tray.hicon = nullptr;
      g_tray.owns_icon = false;
      g_tray.hwnd = nullptr;
      g_tray.running = false;
    }
  });

  {
    std::lock_guard<std::mutex> lk(g_tray.mu);
    g_tray.worker = std::move(worker);
  }

  const DWORD waitRes = ::WaitForSingleObject(sync->ready_ev.Get(), 3000);
  if (waitRes != WAIT_OBJECT_0 || !sync->ok.load(std::memory_order_acquire)) {
    sync->aborted.store(true, std::memory_order_release);
    HWND hwnd = nullptr;
    std::thread prior;
    {
      std::lock_guard<std::mutex> lk(g_tray.mu);
      if (g_tray.generation == myGen) {
        ++g_tray.generation;
        hwnd = g_tray.hwnd;
        g_tray.hwnd = nullptr;
        g_tray.callback = nullptr;
        g_tray.user_data = nullptr;
        g_tray.running = false;
        prior = std::move(g_tray.worker);
      }
    }
    if (hwnd) {
      ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
    }
    if (prior.joinable()) {
      if (waitRes == WAIT_TIMEOUT) {
        prior.detach();
      } else {
        prior.join();
      }
    }
    return AINET_ERR_INIT_FAILED;
  }
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_tray_update(const AinetTrayConfig* config) {
  if (!config) return AINET_ERR_INVALID_ARG;
  HWND hwnd = nullptr;
  {
    std::lock_guard<std::mutex> lk(g_tray.mu);
    hwnd = g_tray.hwnd;
    if (!hwnd) return AINET_ERR_INIT_FAILED;
    if (config->tooltip_utf8) g_tray.tooltip = utf8ToWide(config->tooltip_utf8);
    g_tray.is_paused = config->is_paused;
    g_tray.is_view_only = config->is_view_only;
    if (config->callback) {
      g_tray.callback = config->callback;
      g_tray.user_data = config->user_data;
    }
  }
  ::PostMessageW(hwnd, WM_TRAY_UPDATE, 0, 0);
  return AINET_OK;
}

AINET_API void AINET_CALL ainet_tray_stop(void) {
  HWND hwnd = nullptr;
  std::thread prior;
  {
    std::lock_guard<std::mutex> lk(g_tray.mu);
    ++g_tray.generation;
    hwnd = g_tray.hwnd;
    g_tray.hwnd = nullptr;
    g_tray.callback = nullptr;
    g_tray.user_data = nullptr;
    g_tray.running = false;
    prior = std::move(g_tray.worker);
  }
  if (hwnd) {
    ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
  }
  if (prior.joinable()) {
    prior.join();
  }
}

// --------------------------------------------------------------------------
// AUMID, Install Registration, Shortcuts & MOTW ADS
// --------------------------------------------------------------------------
AINET_API int32_t AINET_CALL ainet_set_aumid(const char* aumid_utf8) {
  const std::wstring aumid =
      (aumid_utf8 && aumid_utf8[0] != '\0') ? utf8ToWide(aumid_utf8) : std::wstring(kDefaultAumid);
  HRESULT hr = ::SetCurrentProcessExplicitAppUserModelID(aumid.c_str());
  if (FAILED(hr)) {
    setLastError(formatHr("SetCurrentProcessExplicitAppUserModelID failed", hr));
    return AINET_ERR_OS_FAILED;
  }
  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_register_install(const AinetInstallRegOptions* options) {
  if (!options) return AINET_ERR_INVALID_ARG;
  ThreadComScope com(COINIT_APARTMENTTHREADED);

  const std::wstring aumid =
      (options->aumid_utf8 && options->aumid_utf8[0] != '\0')
          ? utf8ToWide(options->aumid_utf8)
          : std::wstring(kDefaultAumid);
  ::SetCurrentProcessExplicitAppUserModelID(aumid.c_str());

  if (options->uninstall) {
    std::error_code ec;
    const std::wstring desktop = resolveDesktopDir();
    if (!desktop.empty()) {
      fs::remove(fs::path(desktop) / L"AI NetController.lnk", ec);
    }
    const std::wstring programs = resolveStartMenuProgramsDir();
    if (!programs.empty()) {
      fs::remove_all(fs::path(programs) / kAppNameW, ec);
    }
    HKEY hRun = nullptr;
    if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRegRunKeyW, 0, KEY_SET_VALUE, &hRun) == ERROR_SUCCESS) {
      ::RegDeleteValueW(hRun, L"AINetController");
      ::RegCloseKey(hRun);
    }
    ::RegDeleteKeyW(HKEY_CURRENT_USER, kRegUninstallKeyW);
    ::RegDeleteKeyW(HKEY_CURRENT_USER, kRegAppPathsKeyW);
    return AINET_OK;
  }

  if (!options->target_exe_utf8 || options->target_exe_utf8[0] == '\0') {
    return AINET_ERR_INVALID_ARG;
  }
  const std::wstring exeW = fs::absolute(utf8ToWide(options->target_exe_utf8)).wstring();
  const std::wstring verW =
      (options->app_version_utf8 && options->app_version_utf8[0] != '\0')
          ? utf8ToWide(options->app_version_utf8)
          : L"0.145.0";
  const std::wstring icoW =
      (options->icon_path_utf8 && options->icon_path_utf8[0] != '\0')
          ? fs::absolute(utf8ToWide(options->icon_path_utf8)).wstring()
          : std::wstring{};

  if (options->create_desktop_shortcut) {
    const std::wstring desktop = resolveDesktopDir();
    if (!desktop.empty()) {
      createComShortcut(
          exeW, (fs::path(desktop) / L"AI NetController.lnk").wstring(),
          L"", L"AI NetController — PC Host Agent & Desktop Control Center", icoW, aumid);
    }
  }

  if (options->create_start_menu_shortcut) {
    const std::wstring programs = resolveStartMenuProgramsDir();
    if (!programs.empty()) {
      const fs::path smDir = fs::path(programs) / kAppNameW;
      createComShortcut(
          exeW, (smDir / L"AI NetController.lnk").wstring(),
          L"", L"AI NetController — PC Host Agent & Desktop Control Center", icoW, aumid);
      createComShortcut(
          exeW, (smDir / L"Uninstall AI NetController.lnk").wstring(),
          L"--uninstall", L"Uninstall AI NetController", icoW, aumid);
    }
  }

  if (options->enable_autostart) {
    setRegString(HKEY_CURRENT_USER, kRegRunKeyW, L"AINetController", L"\"" + exeW + L"\"");
  } else {
    HKEY hRun = nullptr;
    if (::RegOpenKeyExW(HKEY_CURRENT_USER, kRegRunKeyW, 0, KEY_SET_VALUE, &hRun) == ERROR_SUCCESS) {
      ::RegDeleteValueW(hRun, L"AINetController");
      ::RegCloseKey(hRun);
    }
  }

  if (options->register_uninstall) {
    const std::wstring installDir = fs::path(exeW).parent_path().wstring();
    const std::wstring displayIcon =
        !icoW.empty() ? (L"\"" + icoW + L"\"") : (L"\"" + exeW + L"\",0");
    const std::wstring uninstallCmd = L"\"" + exeW + L"\" --uninstall";
    setRegString(HKEY_CURRENT_USER, kRegUninstallKeyW, L"DisplayName", kAppNameW);
    setRegString(HKEY_CURRENT_USER, kRegUninstallKeyW, L"DisplayVersion", verW);
    setRegString(HKEY_CURRENT_USER, kRegUninstallKeyW, L"Publisher", kAppNameW);
    setRegString(HKEY_CURRENT_USER, kRegUninstallKeyW, L"DisplayIcon", displayIcon);
    setRegString(HKEY_CURRENT_USER, kRegUninstallKeyW, L"UninstallString", uninstallCmd);
    setRegString(HKEY_CURRENT_USER, kRegUninstallKeyW, L"InstallLocation", installDir);
    setRegDword(HKEY_CURRENT_USER, kRegUninstallKeyW, L"NoModify", 1);
    setRegDword(HKEY_CURRENT_USER, kRegUninstallKeyW, L"NoRepair", 1);
    setRegDword(HKEY_CURRENT_USER, kRegUninstallKeyW, L"EstimatedSize", 32000);

    setRegString(HKEY_CURRENT_USER, kRegAppPathsKeyW, nullptr, exeW);
    setRegString(HKEY_CURRENT_USER, kRegAppPathsKeyW, L"Path", installDir);
  }

  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_write_motw_ads(const char* file_path_utf8, int32_t zone_id) {
  if (!file_path_utf8 || file_path_utf8[0] == '\0') return AINET_ERR_INVALID_ARG;
  std::error_code ec;
  const fs::path absPath = fs::absolute(utf8ToWide(file_path_utf8), ec);
  if (ec || !fs::is_regular_file(absPath, ec)) {
    return AINET_ERR_INVALID_ARG;
  }

  const std::wstring adsPath = absPath.wstring() + L":Zone.Identifier";
  HandleGuard h(::CreateFileW(
      adsPath.c_str(), GENERIC_WRITE, FILE_SHARE_READ, nullptr,
      CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr));
  if (!h) {
    setLastError("Failed to open Zone.Identifier ADS");
    return AINET_ERR_OS_FAILED;
  }

  char payload[64];
  const int n = std::snprintf(
      payload, sizeof(payload), "[ZoneTransfer]\r\nZoneId=%d\r\n", zone_id);
  if (n <= 0) return AINET_ERR_INTERNAL;

  DWORD written = 0;
  if (!::WriteFile(h.Get(), payload, static_cast<DWORD>(n), &written, nullptr) ||
      written != static_cast<DWORD>(n)) {
    return AINET_ERR_OS_FAILED;
  }
  return AINET_OK;
}

// --------------------------------------------------------------------------
// System Metrics & Workstation Lock
// --------------------------------------------------------------------------
namespace {

uint64_t fileTimeToU64(const FILETIME& ft) noexcept {
  return (static_cast<uint64_t>(ft.dwHighDateTime) << 32) |
         static_cast<uint64_t>(ft.dwLowDateTime);
}

struct CpuSampleState {
  std::mutex mu;
  bool has_prev = false;
  bool has_sample = false;
  uint64_t prev_idle = 0;
  uint64_t prev_kernel = 0;
  uint64_t prev_user = 0;
  uint64_t last_sample_tick = 0;
  double last_cpu_percent = 0.0;
} g_cpuSample;

}  // namespace

AINET_API int32_t AINET_CALL ainet_get_system_metrics(AinetSystemMetrics* out_metrics) {
  if (!out_metrics) return AINET_ERR_INVALID_ARG;
  *out_metrics = {};

  // 1. CPU utilization via GetSystemTimes delta (kernel time includes idle time)
  FILETIME idleFt{};
  FILETIME kernelFt{};
  FILETIME userFt{};
  if (!::GetSystemTimes(&idleFt, &kernelFt, &userFt)) {
    setLastError("GetSystemTimes failed");
    return AINET_ERR_OS_FAILED;
  }
  {
    const uint64_t idleNow = fileTimeToU64(idleFt);
    const uint64_t kernelNow = fileTimeToU64(kernelFt);
    const uint64_t userNow = fileTimeToU64(userFt);
    const uint64_t tickNow = ::GetTickCount64();

    std::lock_guard<std::mutex> lk(g_cpuSample.mu);
    if (!g_cpuSample.has_prev) {
      g_cpuSample.has_prev = true;
      g_cpuSample.prev_idle = idleNow;
      g_cpuSample.prev_kernel = kernelNow;
      g_cpuSample.prev_user = userNow;
      g_cpuSample.last_sample_tick = tickNow;
      g_cpuSample.last_cpu_percent = 0.0;
      out_metrics->cpu_percent = 0.0;
    } else if (g_cpuSample.has_sample && (tickNow - g_cpuSample.last_sample_tick) < 250) {
      out_metrics->cpu_percent = g_cpuSample.last_cpu_percent;
    } else {
      const uint64_t dIdle = idleNow - g_cpuSample.prev_idle;
      const uint64_t dKernel = kernelNow - g_cpuSample.prev_kernel;
      const uint64_t dUser = userNow - g_cpuSample.prev_user;
      const uint64_t total = dKernel + dUser;
      if (total > 0 && total >= dIdle) {
        const uint64_t busy = total - dIdle;
        const double pct =
            std::clamp((static_cast<double>(busy) / static_cast<double>(total)) * 100.0, 0.0, 100.0);
        g_cpuSample.last_cpu_percent = pct;
        g_cpuSample.has_sample = true;
        out_metrics->cpu_percent = pct;
      } else {
        out_metrics->cpu_percent = g_cpuSample.last_cpu_percent;
      }
      g_cpuSample.prev_idle = idleNow;
      g_cpuSample.prev_kernel = kernelNow;
      g_cpuSample.prev_user = userNow;
      g_cpuSample.last_sample_tick = tickNow;
    }
  }

  // 2. Physical RAM usage via GlobalMemoryStatusEx
  MEMORYSTATUSEX mem{};
  mem.dwLength = sizeof(mem);
  if (!::GlobalMemoryStatusEx(&mem)) {
    setLastError("GlobalMemoryStatusEx failed");
    return AINET_ERR_OS_FAILED;
  }
  constexpr double kBytesPerGb = 1024.0 * 1024.0 * 1024.0;
  const double totalRam = static_cast<double>(mem.ullTotalPhys);
  const double availRam = static_cast<double>(mem.ullAvailPhys);
  const double usedRam = (totalRam >= availRam) ? (totalRam - availRam) : 0.0;
  out_metrics->ram_total_gb = totalRam / kBytesPerGb;
  out_metrics->ram_used_gb = usedRam / kBytesPerGb;

  // 3. System drive disk usage via GetDiskFreeSpaceExW
  wchar_t sysDrive[4] = L"C:\\";
  wchar_t winDir[MAX_PATH]{};
  const UINT winLen = ::GetWindowsDirectoryW(winDir, MAX_PATH);
  if (winLen >= 3 && winDir[1] == L':' && (winDir[2] == L'\\' || winDir[2] == L'/')) {
    sysDrive[0] = winDir[0];
  }
  ULARGE_INTEGER freeAvail{};
  ULARGE_INTEGER totalDisk{};
  ULARGE_INTEGER totalFree{};
  if (!::GetDiskFreeSpaceExW(sysDrive, &freeAvail, &totalDisk, &totalFree)) {
    setLastError("GetDiskFreeSpaceExW failed");
    return AINET_ERR_OS_FAILED;
  }
  if (totalDisk.QuadPart > 0) {
    const double totalD = static_cast<double>(totalDisk.QuadPart);
    const double freeD = static_cast<double>(totalFree.QuadPart);
    const double usedD = (totalD >= freeD) ? (totalD - freeD) : 0.0;
    out_metrics->disk_percent = std::clamp((usedD / totalD) * 100.0, 0.0, 100.0);
  }

  return AINET_OK;
}

AINET_API int32_t AINET_CALL ainet_lock_workstation(void) {
  if (!::LockWorkStation()) {
    setLastError("LockWorkStation failed");
    return AINET_ERR_OS_FAILED;
  }
  return AINET_OK;
}

}  // extern "C"
