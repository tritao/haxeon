# Haxeon platform core package

NativeKit for programs without windows: what `haxeon-net` and `haxeon-http` build on, and what `haxeon-platform` adds windows,
web views, notifications and the application loop to. Its modules are in `haxeon.platform`, like that package's, whose
[README](../platform/README.md) describes them.

```haxe
import haxeon.platform.core.Runtime;

scoped var runtime = Runtime.startHeadless();
```

A program with no other user of NativeKit is built with one that links no desktop library, and its release on Linux and macOS is
one executable ([NET.md](../../docs/reference/NET.md#programs-without-windows)).

`bindings/` holds the interfaces of `nativekit.h` and `nativekit_net.h`; `tools/update-haxeon-hxi.sh` and
`tools/update-haxeon-net-hxi.sh` regenerate them, and check them with `--check`. The events of windows are among
`PlatformEvent`'s cases, as the pump decodes every event, and `Requests` can open a dialog over a window; only
`haxeon-platform` has a window to give it. The tests are `packages/platform/tests`.
