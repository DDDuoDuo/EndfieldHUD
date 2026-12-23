# Shared Rust core static library (crates/hud-core-ffi) and its C ABI check.
# Built in Release through cargo; on Windows it links the static CRT
# (+crt-static) to match CMAKE_MSVC_RUNTIME_LIBRARY in windows/CMakeLists.txt.

find_program(EHUD_CARGO cargo HINTS "$ENV{USERPROFILE}/.cargo/bin" "$ENV{HOME}/.cargo/bin")
if(NOT EHUD_CARGO)
  if(WIN32)
    message(FATAL_ERROR "cargo is required to build hud-core-ffi on Windows")
  else()
    message(STATUS "cargo not found: skipping hud-core-ffi targets")
    return()
  endif()
endif()

cmake_path(SET ehud_rust_workspace NORMALIZE "${CMAKE_CURRENT_SOURCE_DIR}/..")
set(ehud_rust_include_dir "${ehud_rust_workspace}/crates/hud-core-ffi/include")
set(ehud_rust_target_dir "${CMAKE_CURRENT_BINARY_DIR}/rust-target")

file(GLOB_RECURSE ehud_rust_sources CONFIGURE_DEPENDS
  "${ehud_rust_workspace}/Cargo.toml"
  "${ehud_rust_workspace}/Cargo.lock"
  "${ehud_rust_workspace}/rust-toolchain.toml"
  "${ehud_rust_workspace}/.cargo/config.toml"
  "${ehud_rust_workspace}/crates/hud-core/Cargo.toml"
  "${ehud_rust_workspace}/crates/hud-core/src/*.rs"
  "${ehud_rust_workspace}/crates/hud-core-ffi/Cargo.toml"
  "${ehud_rust_workspace}/crates/hud-core-ffi/src/*.rs")

if(WIN32)
  set(ehud_rust_core_lib "${ehud_rust_target_dir}/x86_64-pc-windows-msvc/release/hud_core_ffi.lib")
  add_custom_command(
    OUTPUT "${ehud_rust_core_lib}"
    COMMAND "${CMAKE_COMMAND}" -E env
      "CARGO_TARGET_DIR=${ehud_rust_target_dir}"
      "CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_RUSTFLAGS=-C target-feature=+crt-static"
      "${EHUD_CARGO}" build --locked --manifest-path "${ehud_rust_workspace}/Cargo.toml"
      -p hud-core-ffi --release --target x86_64-pc-windows-msvc
    DEPENDS ${ehud_rust_sources}
    WORKING_DIRECTORY "${ehud_rust_workspace}"
    COMMENT "Building hud-core-ffi (x86_64-pc-windows-msvc, Release, +crt-static)"
    VERBATIM)
else()
  set(ehud_rust_core_lib "${ehud_rust_target_dir}/release/libhud_core_ffi.a")
  add_custom_command(
    OUTPUT "${ehud_rust_core_lib}"
    COMMAND "${CMAKE_COMMAND}" -E env
      "CARGO_TARGET_DIR=${ehud_rust_target_dir}"
      "${EHUD_CARGO}" build --locked --manifest-path "${ehud_rust_workspace}/Cargo.toml"
      -p hud-core-ffi --release
    DEPENDS ${ehud_rust_sources}
    WORKING_DIRECTORY "${ehud_rust_workspace}"
    COMMENT "Building hud-core-ffi (Release)"
    VERBATIM)
endif()

add_custom_target(hud_core_ffi_build DEPENDS "${ehud_rust_core_lib}")

add_library(hud_core_ffi STATIC IMPORTED GLOBAL)
set_target_properties(hud_core_ffi PROPERTIES
  IMPORTED_LOCATION "${ehud_rust_core_lib}"
  INTERFACE_INCLUDE_DIRECTORIES "${ehud_rust_include_dir}")
if(WIN32)
  # Matches `rustc --print=native-static-libs` for x86_64-pc-windows-msvc (+crt-static).
  set_property(TARGET hud_core_ffi PROPERTY INTERFACE_LINK_LIBRARIES
    kernel32 ntdll userenv ws2_32 dbghelp synchronization)
else()
  set_property(TARGET hud_core_ffi PROPERTY INTERFACE_LINK_LIBRARIES
    Threads::Threads ${CMAKE_DL_LIBS} m)
endif()
add_dependencies(hud_core_ffi hud_core_ffi_build)

if(BUILD_TESTING)
  add_executable(hud_core_ffi_tests tests/hud_core_ffi_tests.cpp)
  target_include_directories(hud_core_ffi_tests PRIVATE "${ehud_rust_include_dir}")
  target_link_libraries(hud_core_ffi_tests PRIVATE hud_core_ffi)
  if(MSVC)
    target_compile_options(hud_core_ffi_tests PRIVATE /W4 /permissive- /EHsc)
  else()
    target_compile_options(hud_core_ffi_tests PRIVATE -Wall -Wextra -Wpedantic)
  endif()
  add_test(NAME hud_core_ffi_contracts COMMAND hud_core_ffi_tests "${EHUD_MAP_RESOURCE_DIR}")
  set_tests_properties(hud_core_ffi_contracts PROPERTIES TIMEOUT 60)
endif()
