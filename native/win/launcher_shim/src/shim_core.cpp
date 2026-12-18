#include "shim_core.hpp"
#include "json_mini.hpp"

#include <windows.h>

#include <atomic>
#include <cstdio>
#include <ctime>
#include <cwchar>
#include <filesystem>
#include <system_error>

namespace fs = std::filesystem;

namespace ainet::shim {

namespace {

std::atomic<uint64_t> g_tmpSeq{1};

std::string utcNowIso() {
  std::time_t now = std::time(nullptr);
  std::tm utc{};
  gmtime_s(&utc, &now);
  char buf[32];
  std::snprintf(
      buf,
      sizeof(buf),
      "%04d-%02d-%02dT%02d:%02d:%02dZ",
      utc.tm_year + 1900,
      utc.tm_mon + 1,
      utc.tm_mday,
      utc.tm_hour,
      utc.tm_min,
      utc.tm_sec);
  return std::string(buf);
}

std::optional<std::string> readVersionJsonFile(const fs::path& path) {
  auto raw = readUtf8(path);
  if (!raw.has_value()) return std::nullopt;
  auto parsed = json::parseJson(*raw);
  if (!parsed.has_value()) return std::nullopt;
  std::string ver = parsed->getString("version");
  if (!isSafeVersionString(ver)) return std::nullopt;
  return ver;
}

bool writeVersionJsonFile(const fs::path& path, const std::string& version) {
  json::JsonObject obj;
  obj["version"] = version;
  obj["updatedAt"] = utcNowIso();
  return atomicWriteUtf8(path, json::dumpJson(json::JsonValue(std::move(obj))));
}

void recordUpdateState(
    const fs::path& rootDir,
    const std::string& state,
    const std::string& currentVer,
    const std::string& previousVer,
    const std::string& pendingVer,
    const std::string& lastEvent,
    const std::string& lastError = "") {
  const fs::path statePath = rootDir / L"update_state.json";
  json::JsonArray history;
  if (auto existingRaw = readUtf8(statePath)) {
    if (auto parsed = json::parseJson(*existingRaw)) {
      if (const auto* obj = parsed->asObject()) {
        auto it = obj->find("history");
        if (it != obj->end() && it->second.isArray()) {
          const auto& prevHist = *it->second.asArray();
          const size_t start = prevHist.size() > 15 ? prevHist.size() - 15 : 0;
          for (size_t i = start; i < prevHist.size(); ++i) {
            history.push_back(prevHist[i]);
          }
        }
      }
    }
  }

  json::JsonObject entry;
  entry["timestamp"] = utcNowIso();
  entry["state"] = state;
  entry["event"] = lastEvent;
  if (!pendingVer.empty()) entry["pendingVersion"] = pendingVer;
  if (!currentVer.empty()) entry["currentVersion"] = currentVer;
  if (!lastError.empty()) entry["error"] = lastError;
  history.push_back(json::JsonValue(std::move(entry)));

  json::JsonObject root;
  root["state"] = state;
  root["currentVersion"] = currentVer;
  root["previousVersion"] = previousVer;
  root["pendingVersion"] = pendingVer;
  root["lastEvent"] = lastEvent;
  root["lastError"] = lastError;
  root["updatedAt"] = utcNowIso();
  root["history"] = json::JsonValue(std::move(history));
  atomicWriteUtf8(statePath, json::dumpJson(json::JsonValue(std::move(root))));
}

bool checkHealthFile(const fs::path& healthFile, const std::string& expectedVersion) {
  auto raw = readUtf8(healthFile);
  if (!raw.has_value()) return false;
  auto parsed = json::parseJson(*raw);
  if (!parsed.has_value()) return false;
  if (parsed->getString("status") != "healthy") return false;
  std::string reportedVer = parsed->getString("version");
  return reportedVer.empty() || reportedVer == expectedVersion;
}

bool launchChildProcess(
    const PayloadSpec& spec,
    const fs::path& workingDir,
    const fs::path& healthFile,
    const std::vector<std::wstring>& passthroughArgs,
    PROCESS_INFORMATION& outPi) {
  ZeroMemory(&outPi, sizeof(outPi));
  std::vector<std::wstring> allArgs = spec.args;
  allArgs.push_back(L"--health-file");
  allArgs.push_back(healthFile.wstring());
  for (const auto& extra : passthroughArgs) {
    allArgs.push_back(extra);
  }

  std::wstring cmdLine = buildCommandLine(spec.entrypoint, allArgs);
  BOOL ok = FALSE;
  for (int attempt = 0; attempt < 5; ++attempt) {
    STARTUPINFOW si{};
    si.cb = sizeof(si);
    ok = CreateProcessW(
        spec.entrypoint.c_str(),
        cmdLine.data(),
        nullptr,
        nullptr,
        FALSE,
        CREATE_UNICODE_ENVIRONMENT,
        nullptr,
        workingDir.c_str(),
        &si,
        &outPi);
    if (ok) break;
    if (GetLastError() != ERROR_SHARING_VIOLATION) break;
    Sleep(50);
  }
  return ok != FALSE;
}

void removeFileQuiet(const fs::path& p) {
  std::error_code ec;
  fs::remove(p, ec);
}

bool versionExistsAndRunnable(const fs::path& rootDir, const std::string& ver) {
  if (!isSafeVersionString(ver)) return false;
  return loadPayloadSpec(rootDir / L"versions" / utf8ToWide(ver)).has_value();
}

std::string resolveRollbackTarget(
    const fs::path& rootDir,
    const std::string& failedVer) {
  auto cur = readVersionJsonFile(rootDir / L"current.json");
  if (cur.has_value() && *cur != failedVer && versionExistsAndRunnable(rootDir, *cur)) {
    return *cur;
  }
  auto prev = readVersionJsonFile(rootDir / L"previous.json");
  if (prev.has_value() && *prev != failedVer && versionExistsAndRunnable(rootDir, *prev)) {
    return *prev;
  }
  return "";
}

fs::path getCurrentExeDir() {
  std::vector<wchar_t> exeBuf(MAX_PATH, L'\0');
  for (;;) {
    const DWORD exeLen = GetModuleFileNameW(
        nullptr, exeBuf.data(), static_cast<DWORD>(exeBuf.size()));
    if (exeLen == 0) break;
    if (exeLen < exeBuf.size() && GetLastError() != ERROR_INSUFFICIENT_BUFFER) {
      return fs::path(std::wstring(exeBuf.data(), exeLen)).parent_path();
    }
    if (exeBuf.size() >= 32768) break;
    exeBuf.resize(exeBuf.size() * 2, L'\0');
  }
  return fs::current_path();
}

bool hasArgFlag(const std::vector<std::wstring>& args, const wchar_t* flag) {
  for (const auto& a : args) {
    if (_wcsicmp(a.c_str(), flag) == 0) return true;
  }
  return false;
}

bool launchPortableProcess(
    const fs::path& exePath,
    const fs::path& workingDir,
    const std::vector<std::wstring>& args,
    PROCESS_INFORMATION& outPi) {
  ZeroMemory(&outPi, sizeof(outPi));
  std::wstring cmdLine = buildCommandLine(exePath, args);
  STARTUPINFOW si{};
  si.cb = sizeof(si);
  BOOL ok = CreateProcessW(
      exePath.c_str(),
      cmdLine.data(),
      nullptr,
      nullptr,
      FALSE,
      CREATE_UNICODE_ENVIRONMENT,
      nullptr,
      workingDir.c_str(),
      &si,
      &outPi);
  return ok != FALSE;
}

}  // namespace

std::filesystem::path defaultInstallRoot() {
  wchar_t buf[MAX_PATH]{};
  DWORD len = GetEnvironmentVariableW(L"AINET_ROOT_DIR", buf, MAX_PATH);
  if (len > 0 && len < MAX_PATH) {
    return fs::path(std::wstring(buf, len));
  }
  len = GetEnvironmentVariableW(L"LOCALAPPDATA", buf, MAX_PATH);
  if (len > 0 && len < MAX_PATH) {
    return fs::path(std::wstring(buf, len)) / L"Programs" / L"AI NetController";
  }
  std::vector<wchar_t> exeBuf(MAX_PATH, L'\0');
  for (;;) {
    const DWORD exeLen = GetModuleFileNameW(
        nullptr, exeBuf.data(), static_cast<DWORD>(exeBuf.size()));
    if (exeLen == 0) break;
    if (exeLen < exeBuf.size() && GetLastError() != ERROR_INSUFFICIENT_BUFFER) {
      return fs::path(std::wstring(exeBuf.data(), exeLen)).parent_path();
    }
    if (exeBuf.size() >= 32768) break;
    exeBuf.resize(exeBuf.size() * 2, L'\0');
  }
  return fs::current_path();
}

bool isSafeVersionString(const std::string& version) {
  if (version.empty() || version.size() > 64) return false;
  if (version == "." || version == "..") return false;
  for (unsigned char c : version) {
    const bool ok =
        (c >= 'a' && c <= 'z') ||
        (c >= 'A' && c <= 'Z') ||
        (c >= '0' && c <= '9') ||
        c == '.' || c == '-' || c == '_';
    if (!ok) return false;
  }
  return true;
}

std::optional<PayloadSpec> loadPayloadSpec(const fs::path& versionDir) {
  std::error_code ec;
  if (!fs::is_directory(versionDir, ec)) {
    return std::nullopt;
  }
  const fs::path canonicalRoot = fs::weakly_canonical(versionDir, ec);
  if (ec) return std::nullopt;

  std::string entryRel = "AI_NetController_HostAgent.exe";
  std::vector<std::wstring> args;

  const fs::path payloadPath = versionDir / L"payload.json";
  if (fs::is_regular_file(payloadPath, ec)) {
    auto raw = readUtf8(payloadPath);
    if (!raw.has_value()) return std::nullopt;
    auto parsed = json::parseJson(*raw);
    if (!parsed.has_value()) return std::nullopt;
    std::string specified = parsed->getString("entrypoint");
    if (!specified.empty()) {
      entryRel = specified;
    }
    for (const auto& a : parsed->getStringArray("args")) {
      args.push_back(utf8ToWide(a));
    }
  }

  fs::path relPath = fs::path(utf8ToWide(entryRel));
  if (relPath.is_absolute() || relPath.has_root_name() || relPath.has_root_directory()) {
    return std::nullopt;
  }
  for (const auto& part : relPath) {
    if (part == L"..") {
      return std::nullopt;
    }
  }

  fs::path candidate = fs::weakly_canonical(canonicalRoot / relPath, ec);
  if (ec) return std::nullopt;

  // Enforce strict containment inside versionDir.
  auto rootIt = canonicalRoot.begin();
  auto candIt = candidate.begin();
  for (; rootIt != canonicalRoot.end(); ++rootIt, ++candIt) {
    if (candIt == candidate.end() || *rootIt != *candIt) {
      return std::nullopt;
    }
  }
  if (!fs::is_regular_file(candidate, ec)) {
    return std::nullopt;
  }

  PayloadSpec spec;
  spec.entrypoint = std::move(candidate);
  spec.args = std::move(args);
  return spec;
}

bool atomicWriteUtf8(const fs::path& target, const std::string& content) {
  std::error_code ec;
  fs::create_directories(target.parent_path(), ec);
  const uint64_t seq = g_tmpSeq.fetch_add(1);
  const DWORD pid = GetCurrentProcessId();
  fs::path tmp = target;
  tmp += L".tmp." + std::to_wstring(pid) + L"." + std::to_wstring(seq);

  HANDLE hFile = CreateFileW(
      tmp.c_str(),
      GENERIC_WRITE,
      0,
      nullptr,
      CREATE_ALWAYS,
      FILE_ATTRIBUTE_NORMAL | FILE_FLAG_WRITE_THROUGH,
      nullptr);
  if (hFile == INVALID_HANDLE_VALUE) return false;

  DWORD totalWritten = 0;
  const DWORD toWrite = static_cast<DWORD>(content.size());
  while (totalWritten < toWrite) {
    DWORD chunk = 0;
    if (!WriteFile(hFile, content.data() + totalWritten, toWrite - totalWritten, &chunk, nullptr) || chunk == 0) {
      CloseHandle(hFile);
      removeFileQuiet(tmp);
      return false;
    }
    totalWritten += chunk;
  }
  FlushFileBuffers(hFile);
  CloseHandle(hFile);

  if (!MoveFileExW(tmp.c_str(), target.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
    removeFileQuiet(tmp);
    return false;
  }
  return true;
}

std::optional<std::string> readUtf8(const fs::path& target) {
  HANDLE hFile = CreateFileW(
      target.c_str(),
      GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
      nullptr,
      OPEN_EXISTING,
      FILE_ATTRIBUTE_NORMAL,
      nullptr);
  if (hFile == INVALID_HANDLE_VALUE) return std::nullopt;

  LARGE_INTEGER sizeLi{};
  if (!GetFileSizeEx(hFile, &sizeLi) || sizeLi.QuadPart < 0 || sizeLi.QuadPart > 16 * 1024 * 1024) {
    CloseHandle(hFile);
    return std::nullopt;
  }
  std::string out(static_cast<size_t>(sizeLi.QuadPart), '\0');
  DWORD totalRead = 0;
  const DWORD toRead = static_cast<DWORD>(out.size());
  while (totalRead < toRead) {
    DWORD chunk = 0;
    if (!ReadFile(hFile, out.data() + totalRead, toRead - totalRead, &chunk, nullptr)) {
      CloseHandle(hFile);
      return std::nullopt;
    }
    if (chunk == 0) break;
    totalRead += chunk;
  }
  CloseHandle(hFile);
  out.resize(totalRead);
  return out;
}

std::wstring utf8ToWide(const std::string& s) {
  if (s.empty()) return {};
  int needed = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
  if (needed <= 0) return {};
  std::wstring out(static_cast<size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), needed);
  return out;
}

std::string wideToUtf8(const std::wstring& w) {
  if (w.empty()) return {};
  int needed = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
  if (needed <= 0) return {};
  std::string out(static_cast<size_t>(needed), '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), out.data(), needed, nullptr, nullptr);
  return out;
}

std::wstring quoteWindowsArg(const std::wstring& arg) {
  if (!arg.empty() && arg.find_first_of(L" \t\n\v\"") == std::wstring::npos) {
    return arg;
  }
  std::wstring out;
  out.push_back(L'"');
  for (size_t i = 0; i < arg.size(); ++i) {
    size_t backslashes = 0;
    while (i < arg.size() && arg[i] == L'\\') {
      ++backslashes;
      ++i;
    }
    if (i == arg.size()) {
      out.append(backslashes * 2, L'\\');
      break;
    }
    if (arg[i] == L'"') {
      out.append(backslashes * 2 + 1, L'\\');
      out.push_back(L'"');
    } else {
      out.append(backslashes, L'\\');
      out.push_back(arg[i]);
    }
  }
  out.push_back(L'"');
  return out;
}

std::wstring buildCommandLine(const fs::path& exePath, const std::vector<std::wstring>& args) {
  std::wstring cmd = quoteWindowsArg(exePath.wstring());
  for (const auto& a : args) {
    cmd.push_back(L' ');
    cmd += quoteWindowsArg(a);
  }
  return cmd;
}

int pruneOldVersions(
    const fs::path& versionsDir,
    const std::string& keepCurrent,
    const std::string& keepPrevious) {
  std::error_code ec;
  if (!fs::is_directory(versionsDir, ec)) return 0;
  int removed = 0;
  for (const auto& entry : fs::directory_iterator(versionsDir, ec)) {
    if (!entry.is_directory(ec)) continue;
    const std::string name = wideToUtf8(entry.path().filename().wstring());
    if (name == keepCurrent || (!keepPrevious.empty() && name == keepPrevious)) {
      continue;
    }
    std::error_code rmEc;
    fs::remove_all(entry.path(), rmEc);
    if (!rmEc) {
      ++removed;
    }
  }
  return removed;
}

ShimConfig parseCliArgs(int argc, wchar_t** argv) {
  ShimConfig cfg;
  cfg.rootDir = defaultInstallRoot();

  wchar_t timeoutEnv[32]{};
  DWORD tLen = GetEnvironmentVariableW(L"AINET_HEALTH_TIMEOUT_MS", timeoutEnv, 32);
  if (tLen > 0 && tLen < 32) {
    unsigned long parsed = std::wcstoul(timeoutEnv, nullptr, 10);
    if (parsed > 0) cfg.healthTimeoutMs = static_cast<uint32_t>(parsed);
  }

  for (int i = 1; i < argc; ++i) {
    std::wstring arg = argv[i] ? argv[i] : L"";
    if (arg == L"--root" && i + 1 < argc) {
      cfg.rootDir = fs::path(argv[++i]);
    } else if (arg == L"--health-timeout-ms" && i + 1 < argc) {
      unsigned long val = std::wcstoul(argv[++i], nullptr, 10);
      if (val > 0) cfg.healthTimeoutMs = static_cast<uint32_t>(val);
    } else {
      cfg.passthroughArgs.push_back(std::move(arg));
    }
  }
  return cfg;
}

int runLauncherLoop(const ShimConfig& cfg) {
  const fs::path rootDir = cfg.rootDir;
  const fs::path versionsDir = rootDir / L"versions";
  const fs::path currentPath = rootDir / L"current.json";
  const fs::path pendingPath = rootDir / L"pending.json";
  const fs::path previousPath = rootDir / L"previous.json";
  const fs::path healthFile = rootDir / (L".health_" + std::to_wstring(GetCurrentProcessId()) + L".json");

  std::error_code ec;
  const bool hasManifests =
      fs::is_regular_file(currentPath, ec) ||
      fs::is_regular_file(pendingPath, ec) ||
      fs::is_regular_file(previousPath, ec);
  if (!hasManifests) {
    const fs::path exeDir = getCurrentExeDir();
    fs::path portableDir;
    if (fs::is_regular_file(exeDir / L"ainet_host.exe", ec)) {
      portableDir = exeDir;
    } else if (fs::is_regular_file(rootDir / L"ainet_host.exe", ec)) {
      portableDir = rootDir;
    }
    if (!portableDir.empty()) {
      const fs::path siblingHost = portableDir / L"ainet_host.exe";
      const fs::path siblingUi = portableDir / L"ainet_host_ui.exe";
      if (!hasArgFlag(cfg.passthroughArgs, L"--headless") &&
          fs::is_regular_file(siblingUi, ec)) {
        PROCESS_INFORMATION uiPi{};
        if (launchPortableProcess(siblingUi, portableDir, {}, uiPi)) {
          CloseHandle(uiPi.hThread);
          CloseHandle(uiPi.hProcess);
        }
      }
      PROCESS_INFORMATION hostPi{};
      if (!launchPortableProcess(siblingHost, portableDir, cfg.passthroughArgs, hostPi)) {
        return 1;
      }
      WaitForSingleObject(hostPi.hProcess, INFINITE);
      DWORD exitCode = 0;
      GetExitCodeProcess(hostPi.hProcess, &exitCode);
      CloseHandle(hostPi.hThread);
      CloseHandle(hostPi.hProcess);
      return static_cast<int>(exitCode);
    }
  }

  fs::create_directories(rootDir, ec);
  fs::create_directories(versionsDir, ec);

  for (int cycle = 0; cycle < 100; ++cycle) {
    const std::string curVer = readVersionJsonFile(currentPath).value_or("");
    const std::string prevVer = readVersionJsonFile(previousPath).value_or("");

    // 1. Check pending.json first (staged A/B upgrade awaiting health verification).
    if (auto pendingRaw = readUtf8(pendingPath)) {
      auto pendingJson = json::parseJson(*pendingRaw);
      const std::string pendingVer = pendingJson ? pendingJson->getString("version") : "";
      const int64_t bootAttempts = pendingJson ? pendingJson->getInt("bootAttempts", 0) : kMaxPendingBootAttempts;

      auto pendingSpec = isSafeVersionString(pendingVer)
          ? loadPayloadSpec(versionsDir / utf8ToWide(pendingVer))
          : std::nullopt;

      if (!pendingSpec.has_value() || bootAttempts >= kMaxPendingBootAttempts) {
        // Auto-rollback to previous/current version.
        const std::string fallbackVer = resolveRollbackTarget(rootDir, pendingVer);
        const std::string reason = !pendingSpec.has_value()
            ? "invalid_or_missing_pending_payload"
            : "max_boot_attempts_exceeded";

        removeFileQuiet(pendingPath);
        if (!fallbackVer.empty() && fallbackVer != curVer) {
          writeVersionJsonFile(currentPath, fallbackVer);
        }
        recordUpdateState(
            rootDir,
            "ROLLED_BACK",
            fallbackVer,
            prevVer,
            pendingVer,
            "auto_rollback",
            reason);

        if (fallbackVer.empty()) {
          return 1;
        }
        continue;
      }

      // Increment bootAttempts atomically before launching pending version.
      json::JsonObject updatedPending;
      if (pendingJson && pendingJson->asObject()) {
        updatedPending = *pendingJson->asObject();
      }
      updatedPending["version"] = pendingVer;
      updatedPending["bootAttempts"] = bootAttempts + 1;
      updatedPending["lastAttemptAt"] = utcNowIso();
      atomicWriteUtf8(pendingPath, json::dumpJson(json::JsonValue(std::move(updatedPending))));

      recordUpdateState(
          rootDir,
          "PENDING_VERIFY",
          curVer,
          prevVer,
          pendingVer,
          "launching_pending_attempt_" + std::to_string(bootAttempts + 1));

      removeFileQuiet(healthFile);
      PROCESS_INFORMATION pi{};
      if (!launchChildProcess(*pendingSpec, versionsDir / utf8ToWide(pendingVer), healthFile, cfg.passthroughArgs, pi)) {
        recordUpdateState(
            rootDir,
            "PENDING_VERIFY",
            curVer,
            prevVer,
            pendingVer,
            "spawn_failed",
            "CreateProcessW failed with error " + std::to_string(GetLastError()));
        continue;
      }

      const ULONGLONG startTick = GetTickCount64();
      bool becameHealthy = false;
      bool childExitedEarly = false;
      DWORD earlyExitCode = 1;

      while (true) {
        if (checkHealthFile(healthFile, pendingVer)) {
          becameHealthy = true;
          break;
        }
        DWORD waitRes = WaitForSingleObject(pi.hProcess, cfg.pollIntervalMs);
        if (waitRes == WAIT_OBJECT_0) {
          if (checkHealthFile(healthFile, pendingVer)) {
            becameHealthy = true;
            break;
          }
          GetExitCodeProcess(pi.hProcess, &earlyExitCode);
          childExitedEarly = true;
          break;
        }
        if (GetTickCount64() - startTick >= cfg.healthTimeoutMs) {
          break;
        }
      }

      if (becameHealthy) {
        std::string newPrevious = prevVer;
        if (!curVer.empty() && curVer != pendingVer) {
          writeVersionJsonFile(previousPath, curVer);
          newPrevious = curVer;
        }
        writeVersionJsonFile(currentPath, pendingVer);
        removeFileQuiet(pendingPath);
        pruneOldVersions(versionsDir, pendingVer, newPrevious);
        recordUpdateState(
            rootDir,
            "COMMITTED",
            pendingVer,
            newPrevious,
            "",
            "committed");

        WaitForSingleObject(pi.hProcess, INFINITE);
        DWORD exitCode = 0;
        GetExitCodeProcess(pi.hProcess, &exitCode);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        removeFileQuiet(healthFile);

        if (exitCode == kExitCodeApplyUpdate) {
          recordUpdateState(rootDir, "APPLYING_UPDATE", pendingVer, newPrevious, "", "exit_code_42");
          continue;
        }
        return static_cast<int>(exitCode);
      }

      if (!childExitedEarly) {
        TerminateProcess(pi.hProcess, 1);
        WaitForSingleObject(pi.hProcess, 3000);
        recordUpdateState(
            rootDir,
            "PENDING_VERIFY",
            curVer,
            prevVer,
            pendingVer,
            "health_timeout",
            "Timed out waiting for healthy status");
      } else {
        recordUpdateState(
            rootDir,
            "PENDING_VERIFY",
            curVer,
            prevVer,
            pendingVer,
            "pending_crashed",
            "Child exited prematurely with code " + std::to_string(earlyExitCode));
      }

      CloseHandle(pi.hThread);
      CloseHandle(pi.hProcess);
      removeFileQuiet(healthFile);
      continue;
    }

    // 2. Normal boot from current.json (fallback to previous.json if current is broken).
    std::string targetVer = curVer;
    auto targetSpec = isSafeVersionString(targetVer)
        ? loadPayloadSpec(versionsDir / utf8ToWide(targetVer))
        : std::nullopt;
    if (!targetSpec.has_value() && isSafeVersionString(prevVer) && prevVer != curVer) {
      targetSpec = loadPayloadSpec(versionsDir / utf8ToWide(prevVer));
      if (targetSpec.has_value()) {
        targetVer = prevVer;
        writeVersionJsonFile(currentPath, targetVer);
      }
    }

    if (!targetSpec.has_value()) {
      recordUpdateState(
          rootDir,
          "ERROR",
          curVer,
          prevVer,
          "",
          "no_runnable_version",
          "Neither current.json nor previous.json points to a valid version payload");
      return 1;
    }

    removeFileQuiet(healthFile);
    PROCESS_INFORMATION pi{};
    if (!launchChildProcess(*targetSpec, versionsDir / utf8ToWide(targetVer), healthFile, cfg.passthroughArgs, pi)) {
      recordUpdateState(
          rootDir,
          "ERROR",
          targetVer,
          prevVer,
          "",
          "spawn_failed",
          "CreateProcessW failed with error " + std::to_string(GetLastError()));
      return 1;
    }

    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exitCode = 0;
    GetExitCodeProcess(pi.hProcess, &exitCode);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    removeFileQuiet(healthFile);

    if (exitCode == kExitCodeApplyUpdate) {
      if (!fs::is_regular_file(pendingPath, ec)) {
        recordUpdateState(
            rootDir,
            "ERROR",
            targetVer,
            prevVer,
            "",
            "apply_update_missing_pending",
            "Child exited with code 42 but pending.json was not found");
        return 1;
      }
      recordUpdateState(rootDir, "APPLYING_UPDATE", targetVer, prevVer, "", "exit_code_42");
      continue;
    }
    return static_cast<int>(exitCode);
  }

  return 1;
}

}  // namespace ainet::shim
