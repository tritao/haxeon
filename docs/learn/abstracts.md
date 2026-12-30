# Abstracts

Use an `abstract` to give an existing value a distinct type and its own operations with zero runtime wrapper cost.
Inside the abstract, `this` is the underlying `Float`:

```haxe
abstract Metres(Float) {
	public function new(value:Float) {
		this = value;
	}

	public function centimetres():Float {
		return this * 100;
	}
}

function main():Void {
	final width = Metres(1.5);
	println('${width.centimetres()} cm');
}
```

```text title="Output"
150 cm
```

Reach for an `abstract` when you want a zero-cost unit or ID type over a primitive; use a single-field `struct` when
you need a distinct runtime type that implements interfaces like `Hashable` or carries its own reflection metadata.

[Example project](examples/abstracts/) · [Language support](../reference/LANGUAGE_SUPPORT.md)
