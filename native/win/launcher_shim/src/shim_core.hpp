#pragma once

#include <cstdint>
#include <filesystem>
#include <optional>
#include <string>
#include <vector>

namespace ainet::shim {

inline constexpr uint32_t kExitCodeApplyUpdate = 42;
inline constexpr uint32_t kDefaultHealthTimeoutMs = 15000;
inline constexpr uint32_t kDefaultPollIntervalMs = 50;
inline constexpr int64_t kMaxPendingBootAttempts = 2;

struct ShimConfig {
  std::filesystem::path rootDir;
  uint32_t healthTimeoutMs = kDefaultHealthTimeoutMs;
  uint32_t pollIntervalMs = kDefaultPollIntervalMs;
  std::vector<std::wstring> passthroughArgs;
};

struct PayloadSpec {
  std::filesystem::path entrypoint;
  std::vector<std::wstring> args;
};

std::filesystem::path defaultInstallRoot();
bool isSafeVersionString(const std::string& version);
std::optional<PayloadSpec> loadPayloadSpec(const std::filesystem::path& versionDir);

bool atomicWriteUtf8(const std::filesystem::path& target, const std::string& content);
std::optional<std::string> readUtf8(const std::filesystem::path& target);

std::wstring utf8ToWide(const std::string& s);
std::string wideToUtf8(const std::wstring& w);
std::wstring quoteWindowsArg(const std::wstring& arg);
std::wstring buildCommandLine(const std::filesystem::path& exePath, const std::vector<std::wstring>& args);

int pruneOldVersions(
    const std::filesystem::path& versionsDir,
    const std::string& keepCurrent,
    const std::string& keepPrevious);

ShimConfig parseCliArgs(int argc, wchar_t** argv);
int runLauncherLoop(const ShimConfig& cfg);

}  // namespace ainet::shim
