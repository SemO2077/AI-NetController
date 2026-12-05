#include "shim_core.hpp"

#include <windows.h>
#include <shellapi.h>

int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
  int argc = 0;
  wchar_t** argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  if (!argv) {
    return 1;
  }
  ainet::shim::ShimConfig cfg = ainet::shim::parseCliArgs(argc, argv);
  LocalFree(argv);
  return ainet::shim::runLauncherLoop(cfg);
}
