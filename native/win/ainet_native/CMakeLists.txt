cmake_minimum_required(VERSION 3.24)

if(POLICY CMP0091)
  cmake_policy(SET CMP0091 NEW)
endif()

project(ainet_native VERSION 0.140.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# Link CRT statically (/MT / /MTd) so ainet_native.dll has zero external VC++ redistributable dependencies.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")

add_library(ainet_native SHARED
  src/com_raii.hpp
  src/dll_main.cpp
  src/gpu_pipeline.cpp
  src/win_os.cpp
  src/native_crypto.cpp
  src/native_crypto_avx2.cpp
)

target_include_directories(ainet_native PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)

target_include_directories(ainet_native PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/src
)

target_compile_definitions(ainet_native PRIVATE
  AINET_NATIVE_EXPORTS
  UNICODE
  _UNICODE
  NOMINMAX
  WIN32_LEAN_AND_MEAN
)

target_link_libraries(ainet_native PRIVATE
  d3d11
  dxgi
  mfplat
  mfuuid
  mf
  evr
  windowscodecs
  crypt32
  bcrypt
  user32
  gdi32
  shell32
  ole32
  oleaut32
  advapi32
  propsys
  winmm
)

if(MSVC)
  target_compile_options(ainet_native PRIVATE
    /W4
    /WX
    /permissive-
    /EHsc
    /utf-8
    $<$<CONFIG:Release>:/GL>
  )
  set_source_files_properties(src/native_crypto_avx2.cpp PROPERTIES
    COMPILE_OPTIONS "/arch:AVX2"
  )
  target_link_options(ainet_native PRIVATE
    $<$<CONFIG:Release>:/LTCG /OPT:REF /OPT:ICF>
  )
endif()

enable_testing()

add_executable(ainet_native_tests
  tests/test_ainet_native.cpp
)

target_include_directories(ainet_native_tests PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/include
  ${CMAKE_CURRENT_SOURCE_DIR}/src
)

target_compile_definitions(ainet_native_tests PRIVATE
  UNICODE
  _UNICODE
  NOMINMAX
  WIN32_LEAN_AND_MEAN
)

target_link_libraries(ainet_native_tests PRIVATE
  crypt32
  user32
  ole32
  windowscodecs
)

if(MSVC)
  target_compile_options(ainet_native_tests PRIVATE
    /W4
    /WX
    /permissive-
    /EHsc
    /utf-8
  )
endif()

add_test(
  NAME AinetNativeTests
  COMMAND ainet_native_tests $<TARGET_FILE:ainet_native>
)
