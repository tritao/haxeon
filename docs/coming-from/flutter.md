# Coming from Flutter

You describe UI in code, run fast in development, and edit while the app stays open. Flutter hot reload updates the Dart
runtime and rebuilds widgets; Haxeon patches compatible code in the running VM while keeping live state, and reloads the
module (via `saveState`/`restoreState`) when stored layout changes.
[Flutter hot reload](https://docs.flutter.dev/tools/hot-reload) · [Live editing](../guides/02-live-editing.md) · [UI basics](../guides/03-ui-basics.md)

UI views rebuild from state on each frame: plain mutable fields on your `App` class (as in
[UI basics](../guides/03-ui-basics.md)) work whenever the host redraws, and `Signal<T>` triggers automatic redraws when
shared reactive state changes (as in [Your first app](../guides/01-first-app.md)).

Widgets and plugins are rewritten against Haxeon's APIs. For native libraries, import C or C++ headers or bind a Rust
`cdylib`. For deployment, Haxeon ships desktop AOT executables, Android debug APKs, and two web bundles: `wasm32`
(linear memory, broad browser support) and `wasm-gc` (uses the browser's Wasm GC). There is no iOS shipping workflow yet.
[C and C++ interop](../guides/04-calling-c-and-cpp.md) · [Platform status](../guides/01-first-app.md) · [Shipping](../guides/05-shipping.md)

## Counter view (`build()` → `view()`)

```dart
class CounterState extends State<Counter> {
  int count = 0;

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      Text('Count: $count'),
      ElevatedButton(
        onPressed: () => setState(() => count++),
        child: const Text('Increment'),
      ),
    ]);
  }
}
```

```haxe
var count = 0;

function view():View {
	return Column([
		Keyed("count", Text('Count: $count')),
		Keyed("inc", Button("Increment", onClick: () -> count++))
	]);
}
```

## Quick reference

| In Flutter or Dart | In Haxeon |
|---|---|
| `Widget` and `build()` | Views from the `ui` package (`Column`, `Row`, `Text`, `Button`). |
| `setState` / `ValueNotifier<T>` | Plain mutable fields on `App`, or `Signal<T>` for reactive updates. |
| `ListView.builder` | `VirtualList` for fixed-height virtualized rows. |
| `Key` | `Keyed(id, child)` to preserve focus, scroll, and identity across frames. |
| `ThemeData` | `Theme` (`Theme.light()`, `Theme.dark()`, `theme.tokens`). |
| `Navigator` | `NavigationStack` and `NavigationController` (`push`, `pop`). |
| `StatelessWidget` skipping equal subtrees | A `struct` implementing `Component` and `Equatable`. |
| `flutter run` and hot reload | `haxeon run --watch` for live patches on desktop (and Android debug host). |
| `pubspec.yaml` and pub | `haxeon.toml` and `haxeon install`. |
| `String?` and `??` | `Null<String>`, `?.`, and `??` under strict null safety. |
| Platform channels or `dart:ffi` | [C/C++ header import](../guides/04-calling-c-and-cpp.md) or [Rust `.hxi`](../guides/07-calling-rust.md). |
| `flutter build` (desktop / web) | `haxeon build --build-mode=release` (desktop) or `--target wasm32` / `wasm-gc` (web). |

[Null safety](../learn/null-safety.md) · [Dart null safety](https://dart.dev/null-safety/understanding-null-safety) · [Project manifest](../reference/MANIFEST.md)
