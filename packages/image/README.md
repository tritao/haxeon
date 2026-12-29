# Haxeon image package

This package exposes NativeKit's optional `image` module (`NativeKit::image`) through `haxeon.image.Images` and
`haxeon.image.RasterImage`. It provides bounded CPU raster probing, decoding (PNG, JPEG, GIF, BMP), resizing and
aspect-preserving thumbnails, and PNG/JPEG encoding with no window or GPU dependency, so both headless tools and desktop
or web apps can use it.

Run the Haxeon package tests:

```sh
./scripts/haxeon test --project packages/image/tests/haxeon.toml
```

Verify or regenerate the cross-target FFI binding after modifying `vendor/nativekit/modules/image/include/nativekit_image.h`:

```sh
./packages/image/tools/update-haxeon-hxi.sh --check
```
