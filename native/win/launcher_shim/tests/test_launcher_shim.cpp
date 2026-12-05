#include "json_mini.hpp"
#include "shim_core.hpp"

#include <windows.h>

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

namespace fs = std::filesystem;
using namespace ainet;

namespace {

#define ASSERT_TRUE(cond) \
  do { \
    if (!(cond)) { \
      std::cerr << "ASSERTION FAILED at " << __FILE__ << ":" << __LINE__ << ": " #cond "\n"; \
      return false; \
    } \
  } while (false)

struct TempDirGuard {
  fs::path path;
  explicit TempDirGuard(const std::wstring& name) {
    wchar_t tmp[MAX_PATH]{};
    GetTempPathW(MAX_PATH, tmp);
    path = fs::path(tmp) / (name + L"_" + std::to_wstring(GetCurrentProcessId()));
    std::error_code ec;
    fs::remove_all(path, ec);
    fs::create_directories(path, ec);
  }
  ~TempDirGuard() {
    std::error_code ec;
    fs::remove_all(path, ec);
  }
};

void writePayload(
    const fs::path& versionsDir,
    const std::string& ver,
    const fs::path& mockAgentExe,
    const std::vector<std::string>& args) {
  const fs::path vDir = versionsDir / shim::utf8ToWide(ver);
  fs::create_directories(vDir);
  const fs::path localExe = vDir / L"AI_NetController_HostAgent.exe";
  fs::copy_file(mockAgentExe, localExe, fs::copy_options::overwrite_existing);

  json::JsonArray argArr;
  for (const auto& a : args) {
    argArr.emplace_back(a);
  }
  json::JsonObject obj;
  obj["version"] = ver;
  obj["entrypoint"] = "AI_NetController_HostAgent.exe";
  obj["args"] = json::JsonValue(std::move(argArr));
  shim::atomicWriteUtf8(vDir / L"payload.json", json::dumpJson(json::JsonValue(std::move(obj))));
}

void writeVersionPointer(const fs::path& path, const std::string& ver) {
  json::JsonObject obj;
  obj["version"] = ver;
  shim::atomicWriteUtf8(path, json::dumpJson(json::JsonValue(std::move(obj))));
}

int runShimExe(const fs::path& shimExe, const fs::path& rootDir, uint32_t healthTimeoutMs = 2000) {
  std::vector<std::wstring> args = {
      L"--root",
      rootDir.wstring(),
      L"--health-timeout-ms",
      std::to_wstring(healthTimeoutMs),
  };
  std::wstring cmdLine = shim::buildCommandLine(shimExe, args);
  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  BOOL ok = CreateProcessW(
      shimExe.c_str(),
      cmdLine.data(),
      nullptr,
      nullptr,
      FALSE,
      CREATE_UNICODE_ENVIRONMENT,
      nullptr,
      rootDir.c_str(),
      &si,
      &pi);
  if (!ok) return -1;
  WaitForSingleObject(pi.hProcess, 30000);
  DWORD code = 999;
  GetExitCodeProcess(pi.hProcess, &code);
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  return static_cast<int>(code);
}

std::vector<std::string> readLines(const fs::path& p) {
  std::vector<std::string> lines;
  std::ifstream ifs(p);
  std::string line;
  while (std::getline(ifs, line)) {
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (!line.empty()) lines.push_back(line);
  }
  return lines;
}

bool testUnitHelpers(const fs::path& mockAgentExe) {
  ASSERT_TRUE(shim::isSafeVersionString("0.130.0"));
  ASSERT_TRUE(shim::isSafeVersionString("0.130.0-beta.1"));
  ASSERT_TRUE(!shim::isSafeVersionString(""));
  ASSERT_TRUE(!shim::isSafeVersionString(".."));
  ASSERT_TRUE(!shim::isSafeVersionString("../evil"));
  ASSERT_TRUE(!shim::isSafeVersionString("0.130.0\\bad"));

  TempDirGuard tmp(L"ainet_unit");
  const fs::path vDir = tmp.path / L"versions" / L"0.130.0";
  fs::create_directories(vDir);
  fs::copy_file(mockAgentExe, vDir / L"AI_NetController_HostAgent.exe");

  // Reject path traversal in payload.json entrypoint.
  shim::atomicWriteUtf8(
      vDir / L"payload.json",
      "{\"entrypoint\":\"../../Windows/System32/cmd.exe\",\"args\":[]}\n");
  ASSERT_TRUE(!shim::loadPayloadSpec(vDir).has_value());

  // Accept valid relative entrypoint.
  shim::atomicWriteUtf8(
      vDir / L"payload.json",
      "{\"entrypoint\":\"AI_NetController_HostAgent.exe\",\"args\":[\"--daemon\"]}\n");
  auto spec = shim::loadPayloadSpec(vDir);
  ASSERT_TRUE(spec.has_value());
  ASSERT_TRUE(spec->args.size() == 1 && spec->args[0] == L"--daemon");

  // Pruning keeps N and N-1 only.
  fs::create_directories(tmp.path / L"versions" / L"0.110.0");
  fs::create_directories(tmp.path / L"versions" / L"0.120.0");
  int removed = shim::pruneOldVersions(tmp.path / L"versions", "0.130.0", "0.120.0");
  ASSERT_TRUE(removed == 1);
  ASSERT_TRUE(!fs::exists(tmp.path / L"versions" / L"0.110.0"));
  ASSERT_TRUE(fs::exists(tmp.path / L"versions" / L"0.120.0"));
  ASSERT_TRUE(fs::exists(tmp.path / L"versions" / L"0.130.0"));
  return true;
}

bool testNormalBoot(const fs::path& shimExe, const fs::path& mockAgentExe) {
  TempDirGuard tmp(L"ainet_normal");
  const fs::path marker = tmp.path / L"launches.log";
  writePayload(
      tmp.path / L"versions",
      "0.120.0",
      mockAgentExe,
      {"--mode", "healthy", "--version", "0.120.0", "--marker-file", shim::wideToUtf8(marker.wstring())});
  writeVersionPointer(tmp.path / L"current.json", "0.120.0");

  int rc = runShimExe(shimExe, tmp.path);
  ASSERT_TRUE(rc == 0);
  auto lines = readLines(marker);
  ASSERT_TRUE(lines.size() == 1);
  ASSERT_TRUE(lines[0] == "0.120.0:healthy:has-health-arg");
  return true;
}

bool testAtomicUpgradeViaExit42AndCommit(const fs::path& shimExe, const fs::path& mockAgentExe) {
  TempDirGuard tmp(L"ainet_upgrade");
  const fs::path marker = tmp.path / L"launches.log";
  const fs::path pendingPath = tmp.path / L"pending.json";

  fs::create_directories(tmp.path / L"versions" / L"0.110.0");
  writePayload(
      tmp.path / L"versions",
      "0.120.0",
      mockAgentExe,
      {
          "--mode", "exit42",
          "--version", "0.120.0",
          "--pending-file", shim::wideToUtf8(pendingPath.wstring()),
          "--pending-version", "0.130.0",
          "--marker-file", shim::wideToUtf8(marker.wstring()),
      });
  writePayload(
      tmp.path / L"versions",
      "0.130.0",
      mockAgentExe,
      {"--mode", "healthy", "--version", "0.130.0", "--marker-file", shim::wideToUtf8(marker.wstring())});
  writeVersionPointer(tmp.path / L"current.json", "0.120.0");

  int rc = runShimExe(shimExe, tmp.path);
  ASSERT_TRUE(rc == 0);

  auto lines = readLines(marker);
  ASSERT_TRUE(lines.size() == 2);
  ASSERT_TRUE(lines[0] == "0.120.0:exit42:has-health-arg");
  ASSERT_TRUE(lines[1] == "0.130.0:healthy:has-health-arg");

  ASSERT_TRUE(!fs::exists(pendingPath));
  auto curJson = json::parseJson(shim::readUtf8(tmp.path / L"current.json").value_or(""));
  auto prevJson = json::parseJson(shim::readUtf8(tmp.path / L"previous.json").value_or(""));
  auto stateJson = json::parseJson(shim::readUtf8(tmp.path / L"update_state.json").value_or(""));
  ASSERT_TRUE(curJson && curJson->getString("version") == "0.130.0");
  ASSERT_TRUE(prevJson && prevJson->getString("version") == "0.120.0");
  ASSERT_TRUE(stateJson && stateJson->getString("state") == "COMMITTED");

  // Version older than N-1 (0.110.0) should be pruned; N and N-1 preserved.
  ASSERT_TRUE(!fs::exists(tmp.path / L"versions" / L"0.110.0"));
  ASSERT_TRUE(fs::exists(tmp.path / L"versions" / L"0.120.0"));
  ASSERT_TRUE(fs::exists(tmp.path / L"versions" / L"0.130.0"));
  return true;
}

bool testCrashLoopAutoRollback(const fs::path& shimExe, const fs::path& mockAgentExe) {
  TempDirGuard tmp(L"ainet_rollback");
  const fs::path marker = tmp.path / L"launches.log";

  writePayload(
      tmp.path / L"versions",
      "0.120.0",
      mockAgentExe,
      {"--mode", "healthy", "--version", "0.120.0", "--marker-file", shim::wideToUtf8(marker.wstring())});
  writePayload(
      tmp.path / L"versions",
      "0.130.0",
      mockAgentExe,
      {"--mode", "crash", "--version", "0.130.0", "--marker-file", shim::wideToUtf8(marker.wstring())});
  writeVersionPointer(tmp.path / L"current.json", "0.120.0");
  shim::atomicWriteUtf8(tmp.path / L"pending.json", "{\"version\":\"0.130.0\",\"bootAttempts\":0}\n");

  int rc = runShimExe(shimExe, tmp.path);
  ASSERT_TRUE(rc == 0);

  auto lines = readLines(marker);
  ASSERT_TRUE(lines.size() == 3);
  ASSERT_TRUE(lines[0] == "0.130.0:crash:has-health-arg");
  ASSERT_TRUE(lines[1] == "0.130.0:crash:has-health-arg");
  ASSERT_TRUE(lines[2] == "0.120.0:healthy:has-health-arg");

  ASSERT_TRUE(!fs::exists(tmp.path / L"pending.json"));
  auto curJson = json::parseJson(shim::readUtf8(tmp.path / L"current.json").value_or(""));
  auto stateJson = json::parseJson(shim::readUtf8(tmp.path / L"update_state.json").value_or(""));
  ASSERT_TRUE(curJson && curJson->getString("version") == "0.120.0");
  ASSERT_TRUE(stateJson && stateJson->getString("state") == "ROLLED_BACK");
  return true;
}

bool testHealthTimeoutAutoRollback(const fs::path& shimExe, const fs::path& mockAgentExe) {
  TempDirGuard tmp(L"ainet_timeout_rb");
  const fs::path marker = tmp.path / L"launches.log";

  writePayload(
      tmp.path / L"versions",
      "0.120.0",
      mockAgentExe,
      {"--mode", "healthy", "--version", "0.120.0", "--marker-file", shim::wideToUtf8(marker.wstring())});
  writePayload(
      tmp.path / L"versions",
      "0.130.0",
      mockAgentExe,
      {"--mode", "hang", "--version", "0.130.0", "--marker-file", shim::wideToUtf8(marker.wstring())});
  writeVersionPointer(tmp.path / L"current.json", "0.120.0");
  shim::atomicWriteUtf8(tmp.path / L"pending.json", "{\"version\":\"0.130.0\",\"bootAttempts\":0}\n");

  int rc = runShimExe(shimExe, tmp.path, 1500);
  auto lines = readLines(marker);
  ASSERT_TRUE(rc == 0);
  ASSERT_TRUE(lines.size() == 3);
  ASSERT_TRUE(lines[0] == "0.130.0:hang:has-health-arg");
  ASSERT_TRUE(lines[1] == "0.130.0:hang:has-health-arg");
  ASSERT_TRUE(lines[2] == "0.120.0:healthy:has-health-arg");

  auto stateJson = json::parseJson(shim::readUtf8(tmp.path / L"update_state.json").value_or(""));
  ASSERT_TRUE(stateJson && stateJson->getString("state") == "ROLLED_BACK");
  return true;
}

}  // namespace

int wmain(int argc, wchar_t** argv) {
  if (argc < 3) {
    std::cerr << "Usage: launcher_shim_tests <AI_NetController.exe> <mock_agent.exe>\n";
    return 2;
  }
  const fs::path shimExe(argv[1]);
  const fs::path mockAgentExe(argv[2]);

  if (!testUnitHelpers(mockAgentExe)) return 1;
  std::cout << "[PASS] testUnitHelpers\n";
  if (!testNormalBoot(shimExe, mockAgentExe)) return 1;
  std::cout << "[PASS] testNormalBoot\n";
  if (!testAtomicUpgradeViaExit42AndCommit(shimExe, mockAgentExe)) return 1;
  std::cout << "[PASS] testAtomicUpgradeViaExit42AndCommit\n";
  if (!testCrashLoopAutoRollback(shimExe, mockAgentExe)) return 1;
  std::cout << "[PASS] testCrashLoopAutoRollback\n";
  if (!testHealthTimeoutAutoRollback(shimExe, mockAgentExe)) return 1;
  std::cout << "[PASS] testHealthTimeoutAutoRollback\n";

  std::cout << "[ALL PASS] 5/5 launcher shim test suites passed.\n";
  return 0;
}
