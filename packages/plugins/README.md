# haxeon-plugins

Generic live-reloading `.hx` source-plugin compiler, loader, and managed lifecycle built on `haxeon-plugin-core` and `haxeon-plugin-host`.

- `haxeon.plugins.SourcePlugin` compiles `.hx` plugin sources in-process using the embedded Haxeon compiler, automatically binds per-plugin `PluginHostRouter` tokens into `haxeon.PluginRpc`, applies live function `Patch`es when ABI-compatible, and falls back to stateful reload with rollback on failure.
- `haxeon.plugins.LivePluginReloader` provides debounced file-change polling and background off-thread recompilation.
- `haxeon.plugins.ManagedSourcePlugin` and `haxeon.plugins.PluginBatchLoader` bundle ref-counted token ownership, target-filtered TOML discovery, pre-compile topological ordering, and atomic rollback.
