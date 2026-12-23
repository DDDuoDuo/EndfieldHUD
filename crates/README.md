# Shared Rust Core

Two crates form the shared core for EndfieldHUD:

- `crates/hud-core`: platform-neutral Rust logic with no OS calls (files, network, clocks and time zones are supplied by callers)
- `crates/hud-core-ffi`: thin C ABI static library (`staticlib`) over `hud-core`, with the handwritten header at `crates/hud-core-ffi/include/hud_core.h`

## ABI rules

- Every operation export returns `hud_status_t` (`int32_t`, `HUD_STATUS_OK == 0`)
- Release builds use `panic = "abort"`, and exports guard against unwinding across the C boundary
- Returned byte buffers and UTF-8 strings (`hud_buffer_t`) are caller-owned and must be released with `hud_buffer_free`

## Linking from a client

### Windows (MSVC x64, static CRT)

Build the static library in Release with `+crt-static` (also configured in `.cargo/config.toml`):

```powershell
cargo build -p hud-core-ffi --release --target x86_64-pc-windows-msvc
```

Link `target/x86_64-pc-windows-msvc/release/hud_core_ffi.lib` with include path `crates/hud-core-ffi/include` and Windows system libraries `kernel32`, `ntdll`, `userenv`, `ws2_32`, `dbghelp` and `synchronization`. In the Windows CMake tree, `windows/cmake/modules/rust_core.cmake` wires this automatically as the `hud_core_ffi` target.

### macOS (Swift / Clang)

Build the static library for each target architecture (`aarch64-apple-darwin` and `x86_64-apple-darwin`) with `MACOSX_DEPLOYMENT_TARGET=10.15.4`:

```sh
cargo build -p hud-core-ffi --release --target aarch64-apple-darwin
cargo build -p hud-core-ffi --release --target x86_64-apple-darwin
```

Combine the two `libhud_core_ffi.a` archives with `lipo -create`, expose `crates/hud-core-ffi/include/hud_core.h` via a Clang/Swift module map, and link the resulting static library into the macOS target.
