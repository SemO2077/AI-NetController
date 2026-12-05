cmake_minimum_required(VERSION 3.24)

if(POLICY CMP0091)
  cmake_policy(SET CMP0091 NEW)
endif()

project(ai_netcontroller_launcher_shim VERSION 0.130.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# Link CRT statically (/MT / /MTd) so AI_NetController.exe has zero external DLL dependencies.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")

add_library(launcher_shim_core STATIC
  src/json_mini.hpp
  src/json_mini.cpp
  src/shim_core.hpp
  src/shim_core.cpp
)

target_include_directories(launcher_shim_core PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/src
)

target_compile_definitions(launcher_shim_core PUBLIC
  UNICODE
  _UNICODE
  NOMINMAX
  WIN32_LEAN_AND_MEAN
)

if(MSVC)
  target_compile_options(launcher_shim_core PRIVATE /W4 /WX /permissive- /EHsc /utf-8 $<$<CONFIG:Release>:/GL>)
endif()

add_executable(AI_NetController WIN32
  src/main_win.cpp
)

target_link_libraries(AI_NetController PRIVATE
  launcher_shim_core
  shell32
)

if(MSVC)
  target_compile_options(AI_NetController PRIVATE /W4 /WX /permissive- /EHsc /utf-8 $<$<CONFIG:Release>:/GL>)
  target_link_options(AI_NetController PRIVATE $<$<CONFIG:Release>:/LTCG /OPT:REF /OPT:ICF>)
endif()

enable_testing()

add_executable(mock_agent
  tests/mock_agent.cpp
)

target_compile_definitions(mock_agent PRIVATE UNICODE _UNICODE NOMINMAX WIN32_LEAN_AND_MEAN)
if(MSVC)
  target_compile_options(mock_agent PRIVATE /W4 /WX /permissive- /EHsc /utf-8)
endif()

add_executable(launcher_shim_tests
  tests/test_launcher_shim.cpp
)

target_link_libraries(launcher_shim_tests PRIVATE
  launcher_shim_core
  shell32
)

if(MSVC)
  target_compile_options(launcher_shim_tests PRIVATE /W4 /WX /permissive- /EHsc /utf-8)
endif()

add_test(
  NAME LauncherShimTests
  COMMAND launcher_shim_tests $<TARGET_FILE:AI_NetController> $<TARGET_FILE:mock_agent>
)
