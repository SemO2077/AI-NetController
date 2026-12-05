#include <windows.h>

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>

namespace fs = std::filesystem;

namespace {

std::string wideToUtf8(const std::wstring& w) {
  if (w.empty()) return {};
  int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
  if (n <= 0) return {};
  std::string out(static_cast<size_t>(n), '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), out.data(), n, nullptr, nullptr);
  return out;
}

void appendLine(const std::wstring& path, const std::string& line) {
  if (path.empty()) return;
  std::ofstream ofs(fs::path(path), std::ios::binary | std::ios::app);
  ofs << line << "\n";
}

}  // namespace

int wmain(int argc, wchar_t** argv) {
  std::wstring mode = L"healthy";
  std::wstring version = L"0.120.0";
  std::wstring healthFile;
  std::wstring markerFile;
  std::wstring pendingFile;
  std::wstring pendingVersion;
  int exitCode = 0;

  for (int i = 1; i < argc; ++i) {
    std::wstring arg = argv[i];
    if (arg == L"--mode" && i + 1 < argc) mode = argv[++i];
    else if (arg == L"--version" && i + 1 < argc) version = argv[++i];
    else if (arg == L"--health-file" && i + 1 < argc) healthFile = argv[++i];
    else if (arg == L"--marker-file" && i + 1 < argc) markerFile = argv[++i];
    else if (arg == L"--pending-file" && i + 1 < argc) pendingFile = argv[++i];
    else if (arg == L"--pending-version" && i + 1 < argc) pendingVersion = argv[++i];
    else if (arg == L"--exit-code" && i + 1 < argc) exitCode = std::stoi(argv[++i]);
  }

  appendLine(markerFile, wideToUtf8(version) + ":" + wideToUtf8(mode) + ":" + (healthFile.empty() ? "no-health-arg" : "has-health-arg"));

  if (mode == L"crash") {
    return exitCode != 0 ? exitCode : 7;
  }
  if (mode == L"hang") {
    Sleep(10000);
    return 0;
  }
  if (mode == L"exit42") {
    if (!pendingFile.empty() && !pendingVersion.empty()) {
      std::ofstream pfs(fs::path(pendingFile), std::ios::binary | std::ios::trunc);
      pfs << "{\"version\":\"" << wideToUtf8(pendingVersion) << "\",\"bootAttempts\":0}\n";
    }
    return 42;
  }

  // Healthy mode: write health JSON and sleep briefly so shim observes it before exit.
  if (!healthFile.empty()) {
    std::ofstream hfs(fs::path(healthFile), std::ios::binary | std::ios::trunc);
    hfs << "{\"status\":\"healthy\",\"version\":\"" << wideToUtf8(version) << "\"}\n";
    hfs.flush();
    Sleep(120);
  }
  return exitCode;
}
