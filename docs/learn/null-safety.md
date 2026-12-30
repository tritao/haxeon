# Null safety

Use `Null<T>` when a value can be absent. `pop()` returns `null` on an empty array, and `map.get` returns `null` for a
missing key. Optional chaining `?.` skips the call when the receiver is `null`, and `??` supplies a default:

```haxe
function label(name:Null<String>):String {
	return name?.toUpperCase() ?? "anonymous";
}

function main():Void {
	final names = ["Ada"];
	println(label(names.pop()));
	println(label(names.pop()));
	final counts:Map<String, Int> = ["Ada" => 3];
	final count = counts.get("Lin") ?? 0;
	println('Lin: $count');
}
```

```text title="Output"
ADA
anonymous
Lin: 0
```

Haxeon checks packages in strict mode by default. This example spells out the setting in `haxeon.toml`:

```toml
entry = "Main"
nullSafety = "strict"
```

See the [null safety reference](../reference/LANGUAGE_SUPPORT.md#null-safety) for the modes and the checks they apply.

[Example project](examples/null-safety/) · [Try in Playground](/playground/?sample=result)
