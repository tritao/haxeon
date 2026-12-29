# haxeon-plugins

Generic live-reloading `.hx` source-plugin runtime and native host callback bridge for Haxeon applications.

- `haxeon.plugins.PluginBridge` installs a retained host dispatch callback across the C ABI (`haxeon_plugin_host`) so dynamically loaded HashLink modules can invoke host services with UTF-8 strings.
- `haxeon.plugins.SourcePlugin` compiles `.hx` plugin sources in-process using the embedded Haxeon compiler, loads the resulting `LoadedModule`, applies live function `Patch`es when ABI-compatible, and falls back to stateful reload (`stateVersion` / `saveState` / `restoreState`) with rollback on failure.
