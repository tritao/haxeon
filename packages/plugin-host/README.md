# haxeon-plugin-host

Compiler-free native plugin host bridge and token-strict RPC router built on `haxeon-plugin-core`.

- `haxeon.plugins.PluginBridge` owns the retained C ABI callback bridge (`haxeon_plugin_host`) across HashLink modules.
- `haxeon.plugins.PluginHostRouter` provides ref-counted, mutex-guarded, token-authenticated routing and typed `ServiceDispatch`.
- Pure-Haxeon manifests, dependency ordering, and SDK generation live in `haxeon-plugin-core`.
- In-process `.hx` source compilation and live reloading live in `haxeon-plugins`.
