# Vendored BLAKE3 C implementation

This directory contains unmodified C and SIMD assembly sources from
[BLAKE3-team/BLAKE3](https://github.com/BLAKE3-team/BLAKE3) release `1.8.9`
(`c/` directory).

## License

Dual-licensed under `CC0-1.0` (`LICENSE_CC0`), `Apache-2.0` (`LICENSE_A2`), and
`Apache-2.0 WITH LLVM-exception` (`LICENSE_A2LLVM`).

## Integration in Haxeon

- Built into `haxeon_blake3_objects` by `cmake/haxeon-blake3.cmake` and linked
  into the native Haxeon runtime (`hl`, `libhl`, `libhaxeon-app`, `libhl-aot`,
  and the Android host library).
- Runtime-dispatched x86_64 SIMD (SSE2, SSE4.1, AVX2, AVX-512) via official
  assembly on Unix/MinGW and official C intrinsics on MSVC/x86; ARM NEON on
  ARM64/ARMv7; portable C fallback on all other architectures.
- Bound by `native/runtime/blake3.c` for `std.crypto.Blake3`.
- WebAssembly builds continue to use the compact freestanding scalar
  implementation in `native/shared/blake3.h` via `native/wasm/blake3/blake3.c`.
