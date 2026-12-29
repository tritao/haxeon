# haxeon-plugin-host

Compiler-free plugin host runtime, TOML manifest discovery, topological dependency ordering, token-strict RPC router, and `@:service` SDK generator for Haxeon applications.

- `haxeon.plugins.PluginManifest` discovers and parses `plugin.toml`, `haxeon.toml [plugin]`, and standalone `.hx` plugin metadata.
- `haxeon.plugins.PluginOrder` performs topological `dependsOn` ordering and API-version checks without linking the embedded compiler.
- `haxeon.plugins.PluginBridge` and `haxeon.plugins.PluginHostRouter` own the retained C ABI callback bridge (`haxeon_plugin_host`) and per-plugin token routing with typed `ServiceDispatch`.
- `haxeon.plugins.PluginSdkGenerator` emits typed virtual plugin SDK modules directly from `@:service` `ServiceMethodInfo` metadata.

For in-process `.hx` source compilation and live reloading, depend on `haxeon-plugins`.
