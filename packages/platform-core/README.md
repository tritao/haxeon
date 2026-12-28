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

`bindings/` holds the interfaces of what needs no window (`NativeKit`) and of `nativekit_net.h` (`NativeKitNet`);
`tools/update-haxeon-hxi.sh` and `tools/update-haxeon-net-hxi.sh` regenerate them, and check them with `--check`. The C
functions of windows and the desktop are `NativeKitWindow`, of `haxeon-platform`. The events of windows are among
`PlatformEvent`'s cases, as the pump decodes every event, so the types of their payloads are here. `tests/` covers
what needs no window (the pump, the async runtime, requests and errors): `haxeon test --project packages/platform-core/tests`.
The tests of windows are `packages/platform/tests`.
