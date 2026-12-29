# haxeon-plugins

Generic live-reloading `.hx` source-plugin compiler and loader built on top of `haxeon-plugin-host`.

- `haxeon.plugins.SourcePlugin` compiles `.hx` plugin sources in-process using the embedded Haxeon compiler, loads the resulting `LoadedModule`, automatically binds per-plugin `PluginHostRouter` tokens into `haxeon.PluginRpc`, applies live function `Patch`es when ABI-compatible, and falls back to stateful reload (`stateVersion` / `saveState` / `restoreState`) with rollback on failure.
- `haxeon.plugins.LivePluginReloader` provides debounced file-change polling and background off-thread recompilation.
- Compiler-free manifests, ordering, RPC routing, SDK generation, and the native C bridge live in `haxeon-plugin-host`.
