#include "ainet_native.h"

#include <windows.h>
#include <wincrypt.h>

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

#define CHECK(cond)                                                                      \
  do {                                                                                   \
    if (!(cond)) {                                                                       \
      std::fprintf(stderr, "[FAIL] %s:%d: %s\n", __FILE__, __LINE__, #cond);             \
      ++g_failures;                                                                      \
    }                                                                                    \
  } while (false)

#define CHECK_EQ(a, b)                                                                   \
  do {                                                                                   \
    const auto va = (a);                                                                 \
    const auto vb = (b);                                                                 \
    if (va != vb) {                                                                      \
      std::fprintf(stderr, "[FAIL] %s:%d: %s != %s\n", __FILE__, __LINE__, #a, #b);      \
      ++g_failures;                                                                      \
    }                                                                                    \
  } while (false)

struct NativeApi {
  HMODULE dll = nullptr;

  decltype(&ainet_abi_version) abi_version = nullptr;
  decltype(&ainet_get_last_error) get_last_error = nullptr;
  decltype(&ainet_enum_monitors) enum_monitors = nullptr;
  decltype(&ainet_capture_create) capture_create = nullptr;
  decltype(&ainet_capture_destroy) capture_destroy = nullptr;
  decltype(&ainet_capture_reconfigure) capture_reconfigure = nullptr;
  decltype(&ainet_capture_set_bitrate) capture_set_bitrate = nullptr;
  decltype(&ainet_capture_request_keyframe) capture_request_keyframe = nullptr;
  decltype(&ainet_capture_encode_next) capture_encode_next = nullptr;
  decltype(&ainet_capture_encode_next_cb) capture_encode_next_cb = nullptr;
  decltype(&ainet_capture_dirty_jpeg) capture_dirty_jpeg = nullptr;
  decltype(&ainet_capture_grab_thumbnail_bgra) capture_grab_thumbnail_bgra = nullptr;
  decltype(&ainet_probe_hw_encoder) probe_hw_encoder = nullptr;
  decltype(&ainet_send_mouse) send_mouse = nullptr;
  decltype(&ainet_send_key) send_key = nullptr;
  decltype(&ainet_send_touch) send_touch = nullptr;
  decltype(&ainet_clipboard_get) clipboard_get = nullptr;
  decltype(&ainet_clipboard_set) clipboard_set = nullptr;
  decltype(&ainet_clipboard_is_echo) clipboard_is_echo = nullptr;
  decltype(&ainet_clipboard_watch_start) clipboard_watch_start = nullptr;
  decltype(&ainet_clipboard_watch_stop) clipboard_watch_stop = nullptr;
  decltype(&ainet_dpapi_seal) dpapi_seal = nullptr;
  decltype(&ainet_dpapi_unseal) dpapi_unseal = nullptr;
  decltype(&ainet_dpapi_free) dpapi_free = nullptr;
  decltype(&ainet_job_create) job_create = nullptr;
  decltype(&ainet_job_assign_current) job_assign_current = nullptr;
  decltype(&ainet_job_assign_pid) job_assign_pid = nullptr;
  decltype(&ainet_job_destroy) job_destroy = nullptr;
  decltype(&ainet_exec_sandboxed) exec_sandboxed = nullptr;
  decltype(&ainet_exec_result_free) exec_result_free = nullptr;
  decltype(&ainet_spawn_detached) spawn_detached = nullptr;
  decltype(&ainet_tray_start) tray_start = nullptr;
  decltype(&ainet_tray_update) tray_update = nullptr;
  decltype(&ainet_tray_stop) tray_stop = nullptr;
  decltype(&ainet_set_aumid) set_aumid = nullptr;
  decltype(&ainet_register_install) register_install = nullptr;
  decltype(&ainet_write_motw_ads) write_motw_ads = nullptr;
  decltype(&ainet_get_system_metrics) get_system_metrics = nullptr;
  decltype(&ainet_lock_workstation) lock_workstation = nullptr;
  decltype(&ainet_chacha20_poly1305_encrypt) chacha_encrypt = nullptr;
  decltype(&ainet_chacha20_poly1305_decrypt) chacha_decrypt = nullptr;
  decltype(&ainet_zero_memory) zero_memory = nullptr;

  template <typename Fn>
  bool resolve(Fn& fn, const char* name) {
    fn = reinterpret_cast<Fn>(::GetProcAddress(dll, name));
    if (!fn) {
      std::fprintf(stderr, "[FAIL] Missing DLL export: %s\n", name);
      ++g_failures;
      return false;
    }
    return true;
  }

  bool load(const wchar_t* path) {
    dll = ::LoadLibraryW(path);
    if (!dll) {
      std::fprintf(stderr, "[FAIL] LoadLibraryW failed (err=%lu)\n", ::GetLastError());
      return false;
    }
    bool ok = true;
    ok &= resolve(abi_version, "ainet_abi_version");
    ok &= resolve(get_last_error, "ainet_get_last_error");
    ok &= resolve(enum_monitors, "ainet_enum_monitors");
    ok &= resolve(capture_create, "ainet_capture_create");
    ok &= resolve(capture_destroy, "ainet_capture_destroy");
    ok &= resolve(capture_reconfigure, "ainet_capture_reconfigure");
    ok &= resolve(capture_set_bitrate, "ainet_capture_set_bitrate");
    ok &= resolve(capture_request_keyframe, "ainet_capture_request_keyframe");
    ok &= resolve(capture_encode_next, "ainet_capture_encode_next");
    ok &= resolve(capture_encode_next_cb, "ainet_capture_encode_next_cb");
    ok &= resolve(capture_dirty_jpeg, "ainet_capture_dirty_jpeg");
    ok &= resolve(capture_grab_thumbnail_bgra, "ainet_capture_grab_thumbnail_bgra");
    ok &= resolve(probe_hw_encoder, "ainet_probe_hw_encoder");
    ok &= resolve(send_mouse, "ainet_send_mouse");
    ok &= resolve(send_key, "ainet_send_key");
    ok &= resolve(send_touch, "ainet_send_touch");
    ok &= resolve(clipboard_get, "ainet_clipboard_get");
    ok &= resolve(clipboard_set, "ainet_clipboard_set");
    ok &= resolve(clipboard_is_echo, "ainet_clipboard_is_echo");
    ok &= resolve(clipboard_watch_start, "ainet_clipboard_watch_start");
    ok &= resolve(clipboard_watch_stop, "ainet_clipboard_watch_stop");
    ok &= resolve(dpapi_seal, "ainet_dpapi_seal");
    ok &= resolve(dpapi_unseal, "ainet_dpapi_unseal");
    ok &= resolve(dpapi_free, "ainet_dpapi_free");
    ok &= resolve(job_create, "ainet_job_create");
    ok &= resolve(job_assign_current, "ainet_job_assign_current");
    ok &= resolve(job_assign_pid, "ainet_job_assign_pid");
    ok &= resolve(job_destroy, "ainet_job_destroy");
    ok &= resolve(exec_sandboxed, "ainet_exec_sandboxed");
    ok &= resolve(exec_result_free, "ainet_exec_result_free");
    ok &= resolve(spawn_detached, "ainet_spawn_detached");
    ok &= resolve(tray_start, "ainet_tray_start");
    ok &= resolve(tray_update, "ainet_tray_update");
    ok &= resolve(tray_stop, "ainet_tray_stop");
    ok &= resolve(set_aumid, "ainet_set_aumid");
    ok &= resolve(register_install, "ainet_register_install");
    ok &= resolve(write_motw_ads, "ainet_write_motw_ads");
    ok &= resolve(get_system_metrics, "ainet_get_system_metrics");
    ok &= resolve(lock_workstation, "ainet_lock_workstation");
    ok &= resolve(chacha_encrypt, "ainet_chacha20_poly1305_encrypt");
    ok &= resolve(chacha_decrypt, "ainet_chacha20_poly1305_decrypt");
    ok &= resolve(zero_memory, "ainet_zero_memory");
    return ok;
  }

  ~NativeApi() {
    if (dll) ::FreeLibrary(dll);
  }
};

void testDpapiParity(const NativeApi& api) {
  std::printf("[TEST] DPAPI seal/unseal & AI_NetController_Config_DPAPI_v1 parity...\n");
  const char* secret = "secret-pairing-token-0130-xyz!";
  char* sealed = nullptr;
  CHECK_EQ(api.dpapi_seal(secret, &sealed), AINET_OK);
  CHECK(sealed != nullptr);
  if (sealed) {
    const std::string s(sealed);
    CHECK(s.rfind("dpapi_v1:", 0) == 0);

    // Unseal via our DLL
    char* plain = nullptr;
    CHECK_EQ(api.dpapi_unseal(sealed, &plain), AINET_OK);
    CHECK(plain != nullptr && std::strcmp(plain, secret) == 0);
    api.dpapi_free(plain);

    // Directly unseal using Win32 CryptUnprotectData + exact Python entropy
    const std::string b64 = s.substr(9);
    DWORD binLen = 0;
    CHECK(::CryptStringToBinaryA(
              b64.c_str(), static_cast<DWORD>(b64.size()), CRYPT_STRING_BASE64,
              nullptr, &binLen, nullptr, nullptr) != FALSE);
    std::vector<BYTE> enc(binLen);
    CHECK(::CryptStringToBinaryA(
              b64.c_str(), static_cast<DWORD>(b64.size()), CRYPT_STRING_BASE64,
              enc.data(), &binLen, nullptr, nullptr) != FALSE);

    const char entropy[] = "AI_NetController_Config_DPAPI_v1";
    DATA_BLOB inBlob{binLen, enc.data()};
    DATA_BLOB entBlob{static_cast<DWORD>(sizeof(entropy) - 1),
                      reinterpret_cast<BYTE*>(const_cast<char*>(entropy))};
    DATA_BLOB outBlob{};
    CHECK(::CryptUnprotectData(&inBlob, nullptr, &entBlob, nullptr, nullptr,
                               CRYPTPROTECT_UI_FORBIDDEN, &outBlob) != FALSE);
    if (outBlob.pbData) {
      const std::string direct(reinterpret_cast<const char*>(outBlob.pbData), outBlob.cbData);
      CHECK_EQ(direct, std::string(secret));
      ::LocalFree(outBlob.pbData);
    }

    api.dpapi_free(sealed);
  }

  // Legacy plaintext passthrough
  char* legacy = nullptr;
  CHECK_EQ(api.dpapi_unseal("legacy-plain-pin", &legacy), AINET_OK);
  CHECK(legacy != nullptr && std::strcmp(legacy, "legacy-plain-pin") == 0);
  api.dpapi_free(legacy);
}

void testChaCha20Poly1305Rfc8439(const NativeApi& api) {
  std::printf("[TEST] ChaCha20-Poly1305 RFC 8439 Section 2.8.2 vector & tamper rejection...\n");
  static constexpr uint8_t kKey[32] = {
      0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
      0x88, 0x89, 0x8a, 0x8b, 0x8c, 0x8d, 0x8e, 0x8f,
      0x90, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97,
      0x98, 0x99, 0x9a, 0x9b, 0x9c, 0x9d, 0x9e, 0x9f,
  };
  static constexpr uint8_t kNonce[12] = {
      0x07, 0x00, 0x00, 0x00, 0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47,
  };
  static constexpr uint8_t kAad[12] = {
      0x50, 0x51, 0x52, 0x53, 0xc0, 0xc1, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7,
  };
  static constexpr char kPt[] =
      "Ladies and Gentlemen of the class of '99: "
      "If I could offer you only one tip for the future, sunscreen would be it.";
  constexpr size_t ptLen = sizeof(kPt) - 1;  // 114 bytes

  static constexpr uint8_t kExpectedCt[114] = {
      0xd3, 0x1a, 0x8d, 0x34, 0x64, 0x8e, 0x60, 0xdb, 0x7b, 0x86, 0xaf, 0xbc, 0x53, 0xef, 0x7e, 0xc2,
      0xa4, 0xad, 0xed, 0x51, 0x29, 0x6e, 0x08, 0xfe, 0xa9, 0xe2, 0xb5, 0xa7, 0x36, 0xee, 0x62, 0xd6,
      0x3d, 0xbe, 0xa4, 0x5e, 0x8c, 0xa9, 0x67, 0x12, 0x82, 0xfa, 0xfb, 0x69, 0xda, 0x92, 0x72, 0x8b,
      0x1a, 0x71, 0xde, 0x0a, 0x9e, 0x06, 0x0b, 0x29, 0x05, 0xd6, 0xa5, 0xb6, 0x7e, 0xcd, 0x3b, 0x36,
      0x92, 0xdd, 0xbd, 0x7f, 0x2d, 0x77, 0x8b, 0x8c, 0x98, 0x03, 0xae, 0xe3, 0x28, 0x09, 0x1b, 0x58,
      0xfa, 0xb3, 0x24, 0xe4, 0xfa, 0xd6, 0x75, 0x94, 0x55, 0x85, 0x80, 0x8b, 0x48, 0x31, 0xd7, 0xbc,
      0x3f, 0xf4, 0xde, 0xf0, 0x8e, 0x4b, 0x7a, 0x9d, 0xe5, 0x76, 0xd2, 0x65, 0x86, 0xce, 0xc6, 0x4b,
      0x61, 0x16,
  };
  static constexpr uint8_t kExpectedTag[16] = {
      0x1a, 0xe1, 0x0b, 0x59, 0x4f, 0x09, 0xe2, 0x6a,
      0x7e, 0x90, 0x2e, 0xcb, 0xd0, 0x60, 0x06, 0x91,
  };

  std::vector<uint8_t> ct(ptLen);
  uint8_t tag[16]{};
  CHECK_EQ(api.chacha_encrypt(
      kKey, kNonce, kAad, sizeof(kAad),
      reinterpret_cast<const uint8_t*>(kPt), ptLen, ct.data(), tag), AINET_OK);
  CHECK(std::memcmp(ct.data(), kExpectedCt, ptLen) == 0);
  CHECK(std::memcmp(tag, kExpectedTag, 16) == 0);

  std::vector<uint8_t> ptOut(ptLen);
  CHECK_EQ(api.chacha_decrypt(
      kKey, kNonce, kAad, sizeof(kAad), ct.data(), ptLen, tag, ptOut.data()), AINET_OK);
  CHECK(std::memcmp(ptOut.data(), kPt, ptLen) == 0);

  // Tamper ciphertext
  ct[17] ^= 0x01;
  CHECK_EQ(api.chacha_decrypt(
      kKey, kNonce, kAad, sizeof(kAad), ct.data(), ptLen, tag, ptOut.data()),
      AINET_ERR_AUTH_TAG_INVALID);
  ct[17] ^= 0x01;

  // Tamper tag
  tag[0] ^= 0x80;
  CHECK_EQ(api.chacha_decrypt(
      kKey, kNonce, kAad, sizeof(kAad), ct.data(), ptLen, tag, ptOut.data()),
      AINET_ERR_AUTH_TAG_INVALID);
  tag[0] ^= 0x80;

  // Tamper AAD
  uint8_t badAad[12]{};
  std::memcpy(badAad, kAad, sizeof(kAad));
  badAad[5] ^= 0x04;
  CHECK_EQ(api.chacha_decrypt(
      kKey, kNonce, badAad, sizeof(badAad), ct.data(), ptLen, tag, ptOut.data()),
      AINET_ERR_AUTH_TAG_INVALID);

  // In-place round-trip + empty plaintext
  std::vector<uint8_t> inplace(reinterpret_cast<const uint8_t*>(kPt),
                               reinterpret_cast<const uint8_t*>(kPt) + ptLen);
  CHECK_EQ(api.chacha_encrypt(
      kKey, kNonce, kAad, sizeof(kAad), inplace.data(), ptLen, inplace.data(), tag), AINET_OK);
  CHECK(std::memcmp(inplace.data(), kExpectedCt, ptLen) == 0);
  CHECK_EQ(api.chacha_decrypt(
      kKey, kNonce, kAad, sizeof(kAad), inplace.data(), ptLen, tag, inplace.data()), AINET_OK);
  CHECK(std::memcmp(inplace.data(), kPt, ptLen) == 0);

  uint8_t emptyTag[16]{};
  CHECK_EQ(api.chacha_encrypt(kKey, kNonce, kAad, sizeof(kAad), nullptr, 0, nullptr, emptyTag), AINET_OK);
  CHECK_EQ(api.chacha_decrypt(kKey, kNonce, kAad, sizeof(kAad), nullptr, 0, emptyTag, nullptr), AINET_OK);

  // SecureZeroMemory check
  uint8_t sensitive[32];
  std::memset(sensitive, 0xA5, sizeof(sensitive));
  api.zero_memory(sensitive, sizeof(sensitive));
  for (uint8_t b : sensitive) {
    CHECK_EQ(b, static_cast<uint8_t>(0));
  }

  // Multi-block AVX2/SSE2 + 64-bit Poly1305 unaligned sizes roundtrip
  for (size_t sz : {size_t{19}, size_t{64}, size_t{128}, size_t{256}, size_t{311}, size_t{1025}, size_t{65539}}) {
    std::vector<uint8_t> bigPt(sz);
    for (size_t i = 0; i < sz; ++i) bigPt[i] = static_cast<uint8_t>((i * 37 + 13) & 0xFF);
    std::vector<uint8_t> bigCt(sz);
    std::vector<uint8_t> bigDec(sz);
    uint8_t bigTag[16]{};
    CHECK_EQ(api.chacha_encrypt(kKey, kNonce, kAad, sizeof(kAad), bigPt.data(), sz, bigCt.data(), bigTag), AINET_OK);
    CHECK_EQ(api.chacha_decrypt(kKey, kNonce, kAad, sizeof(kAad), bigCt.data(), sz, bigTag, bigDec.data()), AINET_OK);
    CHECK(std::memcmp(bigDec.data(), bigPt.data(), sz) == 0);
    // In-place big buffer roundtrip
    CHECK_EQ(api.chacha_encrypt(kKey, kNonce, kAad, sizeof(kAad), bigDec.data(), sz, bigDec.data(), bigTag), AINET_OK);
    CHECK(std::memcmp(bigDec.data(), bigCt.data(), sz) == 0);
    CHECK_EQ(api.chacha_decrypt(kKey, kNonce, kAad, sizeof(kAad), bigDec.data(), sz, bigTag, bigDec.data()), AINET_OK);
    CHECK(std::memcmp(bigDec.data(), bigPt.data(), sz) == 0);
  }
}

void testJobsAndSandboxExec(const NativeApi& api) {
  std::printf("[TEST] JobObject creation, sandboxed stdout capture, timeout kill, detached spawn...\n");
  AinetJobObject* job = nullptr;
  CHECK_EQ(api.job_create(256ULL * 1024ULL * 1024ULL, &job), AINET_OK);
  CHECK(job != nullptr);
  api.job_destroy(job);

  // Sandboxed stdout capture
  {
    AinetExecOptions opts{};
    opts.command_line_utf8 = "cmd.exe /c echo AINET_SANDBOX_OK && echo AINET_STDERR 1>&2";
    opts.timeout_ms = 5000;
    opts.memory_limit_bytes = 256ULL * 1024ULL * 1024ULL;
    opts.hide_window = 1;
    AinetExecResult res{};
    CHECK_EQ(api.exec_sandboxed(&opts, &res), AINET_OK);
    CHECK_EQ(res.exit_code, 0u);
    CHECK_EQ(res.timed_out, 0);
    CHECK(res.stdout_utf8 != nullptr &&
          std::string(res.stdout_utf8).find("AINET_SANDBOX_OK") != std::string::npos);
    CHECK(res.stderr_utf8 != nullptr &&
          std::string(res.stderr_utf8).find("AINET_STDERR") != std::string::npos);
    api.exec_result_free(&res);
  }

  // Sandboxed stdout >1 MiB truncation without OOM/hang
  {
    AinetExecOptions opts{};
    opts.command_line_utf8 =
        "powershell.exe -NoProfile -NonInteractive -Command \"'A' * 1200000\"";
    opts.timeout_ms = 20000;
    opts.memory_limit_bytes = 256ULL * 1024ULL * 1024ULL;
    opts.hide_window = 1;
    AinetExecResult res{};
    CHECK_EQ(api.exec_sandboxed(&opts, &res), AINET_OK);
    CHECK_EQ(res.exit_code, 0u);
    CHECK_EQ(res.timed_out, 0);
    CHECK(res.stdout_utf8 != nullptr);
    CHECK(res.stdout_len <= (1024u * 1024u + 64u));
    CHECK(std::string(res.stdout_utf8).find("truncated at 1 MiB") != std::string::npos);
    api.exec_result_free(&res);
  }

  // Timeout kill verification
  {
    AinetExecOptions opts{};
    opts.command_line_utf8 = "cmd.exe /c ping -n 10 127.0.0.1 >nul";
    opts.timeout_ms = 200;
    opts.hide_window = 1;
    AinetExecResult res{};
    const auto t0 = std::chrono::steady_clock::now();
    const int32_t st = api.exec_sandboxed(&opts, &res);
    const auto elapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t0).count();
    CHECK_EQ(st, AINET_ERR_TIMEOUT);
    CHECK_EQ(res.timed_out, 1);
    CHECK(elapsedMs < 8000);
    api.exec_result_free(&res);
  }

  // Detached process spawn
  {
    wchar_t sysDir[MAX_PATH]{};
    ::GetSystemDirectoryW(sysDir, MAX_PATH);
    std::wstring cmdPath = std::wstring(sysDir) + L"\\cmd.exe";
    int n = ::WideCharToMultiByte(
        CP_UTF8, 0, cmdPath.c_str(), -1, nullptr, 0, nullptr, nullptr);
    std::string cmdUtf8(static_cast<size_t>(n), '\0');
    ::WideCharToMultiByte(
        CP_UTF8, 0, cmdPath.c_str(), -1, cmdUtf8.data(), n, nullptr, nullptr);
    uint32_t pid = 0;
    CHECK_EQ(api.spawn_detached(cmdUtf8.c_str(), "/c exit 0", nullptr, &pid), AINET_OK);
    CHECK(pid > 0);
  }
}

void testMonitorsAndMotwAndOs(const NativeApi& api) {
  std::printf("[TEST] Monitor enumeration, MOTW ADS, AUMID, clipboard, tray lifecycle...\n");
  AinetMonitorInfo mons[16]{};
  int32_t count = 0;
  CHECK_EQ(api.enum_monitors(mons, 16, &count), AINET_OK);
  std::printf("  Enumerated %d attached monitor(s)\n", count);
  for (int32_t i = 0; i < count && i < 16; ++i) {
    CHECK(mons[i].width > 0);
    CHECK(mons[i].height > 0);
    std::printf("  Monitor[%d]: %dx%d rot=%d primary=%d adapter=\"%s\" dev=\"%s\"\n",
                mons[i].index, mons[i].width, mons[i].height,
                mons[i].rotation_deg, mons[i].is_primary,
                mons[i].adapter_name, mons[i].device_name);
  }

  // MOTW ADS
  {
    const fs::path tmpPath = fs::temp_directory_path() / "ainet_motw_test.bin";
    {
      std::ofstream f(tmpPath, std::ios::binary);
      f << "test-payload";
    }
    const std::string utf8Path = tmpPath.u8string().empty()
        ? tmpPath.string()
        : std::string(reinterpret_cast<const char*>(tmpPath.u8string().data()),
                      tmpPath.u8string().size());
    CHECK_EQ(api.write_motw_ads(utf8Path.c_str(), 3), AINET_OK);

    const std::wstring adsW = tmpPath.wstring() + L":Zone.Identifier";
    std::ifstream adsIn(adsW, std::ios::binary);
    CHECK(adsIn.good());
    std::string content((std::istreambuf_iterator<char>(adsIn)), std::istreambuf_iterator<char>());
    CHECK(content.find("[ZoneTransfer]") != std::string::npos);
    CHECK(content.find("ZoneId=3") != std::string::npos);
    adsIn.close();
    std::error_code ec;
    fs::remove(tmpPath, ec);
  }

  // AUMID
  CHECK_EQ(api.set_aumid(nullptr), AINET_OK);

  // Echo-free clipboard (non-fatal if headless Session 0 denies clipboard)
  {
    uint32_t setSeq = 0;
    const int32_t stSet = api.clipboard_set("ainet_native_clip_probe", &setSeq);
    if (stSet == AINET_OK) {
      CHECK_EQ(api.clipboard_is_echo(setSeq), 1);
      CHECK_EQ(api.clipboard_is_echo(setSeq + 999), 0);
      char buf[256]{};
      int32_t len = 0;
      uint32_t getSeq = 0;
      CHECK_EQ(api.clipboard_get(buf, sizeof(buf), &len, &getSeq), AINET_OK);
      CHECK(std::strcmp(buf, "ainet_native_clip_probe") == 0);
    } else {
      std::printf("  Clipboard test skipped/denied in current session (status=%d)\n", stSet);
    }
  }

  // System tray start / update / stop lifecycle
  {
    AinetTrayConfig tcfg{};
    tcfg.tooltip_utf8 = "AI NetController Native Test";
    tcfg.is_paused = 0;
    tcfg.is_view_only = 0;
    if (api.tray_start(&tcfg) == AINET_OK) {
      tcfg.tooltip_utf8 = "AI NetController Native Test (Updated)";
      tcfg.is_paused = 1;
      CHECK_EQ(api.tray_update(&tcfg), AINET_OK);
      api.tray_stop();
    } else {
      std::printf("  Tray start unavailable in headless session\n");
    }
  }

  // Clipboard watcher start / stop twice in a row (regression test for mutex deadlock)
  {
    auto dummyClipCb = [](const char*, uint32_t, void*) {};
    CHECK_EQ(api.clipboard_watch_start(nullptr, nullptr), AINET_ERR_INVALID_ARG);
    for (int iter = 0; iter < 2; ++iter) {
      const int32_t wst = api.clipboard_watch_start(dummyClipCb, nullptr);
      CHECK(wst == AINET_OK || wst == AINET_ERR_INIT_FAILED);
      api.clipboard_watch_stop();
    }
    // Consecutive start without explicit stop between calls
    const int32_t wst1 = api.clipboard_watch_start(dummyClipCb, nullptr);
    const int32_t wst2 = api.clipboard_watch_start(dummyClipCb, nullptr);
    CHECK(wst1 == AINET_OK || wst1 == AINET_ERR_INIT_FAILED);
    CHECK(wst2 == AINET_OK || wst2 == AINET_ERR_INIT_FAILED);
    api.clipboard_watch_stop();
  }

  // System metrics & workstation lock export resolution (never call LockWorkStation in tests!)
  {
    CHECK(api.lock_workstation != nullptr);
    CHECK_EQ(api.get_system_metrics(nullptr), AINET_ERR_INVALID_ARG);

    AinetSystemMetrics m1{};
    CHECK_EQ(api.get_system_metrics(&m1), AINET_OK);
    CHECK(m1.cpu_percent == 0.0);
    CHECK(m1.ram_total_gb > 0.0);
    CHECK(m1.ram_used_gb >= 0.0 && m1.ram_used_gb <= m1.ram_total_gb);
    CHECK(m1.disk_percent >= 0.0 && m1.disk_percent <= 100.0);

    ::Sleep(50);
    AinetSystemMetrics m2{};
    CHECK_EQ(api.get_system_metrics(&m2), AINET_OK);
    CHECK(m2.cpu_percent >= 0.0 && m2.cpu_percent <= 100.0);
    CHECK(m2.ram_total_gb > 0.0);
    CHECK(m2.ram_used_gb >= 0.0 && m2.ram_used_gb <= m2.ram_total_gb);
    CHECK(m2.disk_percent >= 0.0 && m2.disk_percent <= 100.0);

    // Wait past 250ms sample window, then verify immediate rapid back-to-back call
    // retains cached cpu_percent instead of collapsing to 0.0 (unless CI paused >200ms).
    ::Sleep(270);
    AinetSystemMetrics m3{};
    AinetSystemMetrics m4{};
    const auto tSample0 = std::chrono::steady_clock::now();
    CHECK_EQ(api.get_system_metrics(&m3), AINET_OK);
    CHECK_EQ(api.get_system_metrics(&m4), AINET_OK);
    const auto sampleElapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - tSample0).count();
    CHECK(m4.cpu_percent >= 0.0 && m4.cpu_percent <= 100.0);
    if (sampleElapsedMs < 200) {
      CHECK(m4.cpu_percent == m3.cpu_percent);
    }
    std::printf("  SystemMetrics: cpu=%.2f%% (cached=%.2f%%, dt=%lldms) ram=%.2f/%.2f GB disk=%.2f%%\n",
                m3.cpu_percent, m4.cpu_percent, static_cast<long long>(sampleElapsedMs),
                m3.ram_used_gb, m3.ram_total_gb, m3.disk_percent);
  }

  // Safe non-disruptive mouse input validation (zero delta / sentinel coords; tolerate headless Session 0)
  {
    CHECK_EQ(api.send_mouse(nullptr), AINET_ERR_INVALID_ARG);
    AinetMouseInput bad{};
    bad.action = 999;
    CHECK_EQ(api.send_mouse(&bad), AINET_ERR_INVALID_ARG);

    AinetMouseInput noopRel{};
    noopRel.action = AINET_MOUSE_MOVE_REL;
    noopRel.x = 0;
    noopRel.y = 0;
    const int32_t stMove = api.send_mouse(&noopRel);
    CHECK(stMove == AINET_OK || stMove == AINET_ERR_OS_FAILED);

    AinetMouseInput zeroWheel{};
    zeroWheel.action = AINET_MOUSE_WHEEL;
    zeroWheel.x = INT32_MIN;
    zeroWheel.y = INT32_MIN;
    zeroWheel.wheel_delta = 0;
    const int32_t stWheel = api.send_mouse(&zeroWheel);
    CHECK(stWheel == AINET_OK || stWheel == AINET_ERR_OS_FAILED);
    if (stMove != AINET_OK || stWheel != AINET_OK) {
      std::printf("  SendInput unavailable in headless session (move=%d, wheel=%d)\n", stMove, stWheel);
    }
  }
}

void testGpuPipeline(const NativeApi& api) {
  std::printf("[TEST] 0-copy GPU capture & hardware encode (H.264 / HEVC / graceful headless)...\n");
  for (int32_t codec : {AINET_CODEC_H264, AINET_CODEC_HEVC}) {
    char backend[128]{};
    int32_t isHw = 0;
    uint32_t encBytes = 0;
    const int32_t pst = api.probe_hw_encoder(
        codec, 1280, 720, 1, backend, sizeof(backend), &isHw, &encBytes);
    char perr[256]{};
    if (pst != AINET_OK) api.get_last_error(perr, sizeof(perr));
    std::printf("  Probe codec=%d status=%d hw=%d bytes=%u backend=\"%s\" err=\"%s\"\n",
                codec, pst, isHw, encBytes, backend, perr);
    if (pst == AINET_OK) {
      CHECK(encBytes > 0);
    } else {
      CHECK(pst == AINET_ERR_NOT_SUPPORTED ||
            pst == AINET_ERR_INIT_FAILED ||
            pst == AINET_ERR_ENCODE_FAILED ||
            pst == AINET_ERR_OS_FAILED ||
            pst == AINET_STATUS_NEED_MORE);
      CHECK(perr[0] != '\0');
    }

    AinetCaptureConfig cfg{};
    cfg.monitor_index = -1;
    cfg.target_width = 1280;
    cfg.target_height = 720;
    cfg.fps = 30;
    cfg.bitrate_bps = 4'000'000;
    cfg.codec = codec;
    cfg.prefer_hardware = 1;
    cfg.composite_cursor = 1;

    AinetCaptureSession* sess = nullptr;
    const int32_t stCreate = api.capture_create(&cfg, &sess);
    if (stCreate != AINET_OK) {
      char errBuf[256]{};
      api.get_last_error(errBuf, sizeof(errBuf));
      std::printf("  Codec %d unavailable in current session (graceful): %s\n", codec, errBuf);
      CHECK(errBuf[0] != '\0');
      CHECK(sess == nullptr);
      continue;
    }

    CHECK(sess != nullptr);
    CHECK_EQ(api.capture_request_keyframe(sess), AINET_OK);
    CHECK_EQ(api.capture_set_bitrate(sess, 5'000'000), AINET_OK);
    // Dynamic bitrate & encoder reconfigure without device teardown
    cfg.bitrate_bps = 6'000'000;
    CHECK_EQ(api.capture_reconfigure(sess, &cfg), AINET_OK);

    std::vector<uint8_t> pktBuf(2 * 1024 * 1024);
    AinetEncodedPacketInfo pinfo{};
    bool gotEncoded = false;
    for (int attempt = 0; attempt < 15 && !gotEncoded; ++attempt) {
      const int32_t st = api.capture_encode_next(
          sess, 50, pktBuf.data(), static_cast<uint32_t>(pktBuf.size()), &pinfo);
      if (st == AINET_OK && pinfo.bytes_written >= 5) {
        gotEncoded = true;
        const bool hasStartCode =
            pktBuf[0] == 0x00 && pktBuf[1] == 0x00 &&
            ((pktBuf[2] == 0x00 && pktBuf[3] == 0x01) || pktBuf[2] == 0x01);
        CHECK(hasStartCode);
        std::printf("  Codec %d encoded %u bytes (kf=%d hw=%d backend=\"%s\")\n",
                    codec, pinfo.bytes_written, pinfo.is_keyframe,
                    pinfo.is_hardware, pinfo.backend_name);
      }
      ::Sleep(20);
    }

    if (codec == AINET_CODEC_H264) {
      std::vector<uint8_t> jpegBuf(4 * 1024 * 1024);
      AinetDirtyRect rects[32]{};
      AinetDirtyJpegInfo jinfo{};
      const int32_t jst = api.capture_dirty_jpeg(
          sess, 50, 80, jpegBuf.data(), static_cast<uint32_t>(jpegBuf.size()),
          rects, 32, &jinfo);
      if (jst == AINET_OK) {
        CHECK(jinfo.jpeg_bytes_written > 2);
        CHECK_EQ(jpegBuf[0], static_cast<uint8_t>(0xFF));
        CHECK_EQ(jpegBuf[1], static_cast<uint8_t>(0xD8));
        std::printf("  Dirty JPEG emitted %u bytes (%ux%u, full=%d)\n",
                    jinfo.jpeg_bytes_written, jinfo.frame_width,
                    jinfo.frame_height, jinfo.is_full_frame);
      }
    }

    api.capture_destroy(sess);
  }
}

}  // namespace

int wmain(int argc, wchar_t** argv) {
  const wchar_t* dllPath = (argc > 1) ? argv[1] : L"ainet_native.dll";
  NativeApi api;
  if (!api.load(dllPath)) {
    return 1;
  }

  CHECK_EQ(api.abi_version(), AINET_ABI_VERSION);
  testDpapiParity(api);
  testChaCha20Poly1305Rfc8439(api);
  testJobsAndSandboxExec(api);
  testMonitorsAndMotwAndOs(api);
  testGpuPipeline(api);

  if (g_failures == 0) {
    std::printf("[PASS] All ainet_native C++ tests passed.\n");
    return 0;
  }
  std::fprintf(stderr, "[FAIL] %d assertion(s) failed.\n", g_failures);
  return 1;
}
