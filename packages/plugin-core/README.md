# haxeon-plugin-core

Pure-Haxeon, zero-native, zero-compiler plugin metadata, dependency ordering, and typed `@:service` SDK generator.

- `haxeon.plugins.PluginManifest` discovers and parses `plugin.toml`, `haxeon.toml [plugin]`, and standalone `.hx` manifests (including optional `targets` filtering).
- `haxeon.plugins.PluginOrder` resolves topological `dependsOn` graphs and validates API versions without native libraries or the embedded compiler.
- `haxeon.plugins.PluginSdkGenerator` generates typed virtual plugin SDK modules (primitives, `Null<T>`, `Array<T>`, record `typedef`s, and `@:wire` `enum` tagged unions and string enums) from `ServiceMethodInfo` JSON Schemas.
- `haxeon.plugins.PluginUiSchema` and `haxeon.plugins.PluginUiGuestSdk` define the serializable plugin UI widget schema and zero-native guest mirror modules.
