# haxeon-canvas

`haxeon-canvas` provides `haxeon.canvas.*`: retained 2D display lists, vector paths,
paints, images, shaped rich text, offscreen layers, masks, visual effects, and the
GPU-accelerated 2D compositor/renderer backed by NativeKit's `NativeKit::canvas`
module (`vendor/nativekit/modules/canvas`).

`haxeon-ui` builds its retained layout engine and widget framework on top of
`haxeon-canvas`. Applications that only need 2D vector, text, or composited surface
rendering can depend on `haxeon-canvas` directly without pulling in widgets or layout.
