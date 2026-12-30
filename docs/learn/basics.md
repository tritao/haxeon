# Values and functions

A program starts at `main`. Use `final` for a binding assigned once and `var` for one you reassign:

```haxe
function subtotal(unitPrice:Int, quantity:Int) {
	return unitPrice * quantity;
}

function main():Void {
	final item = "notebook";
	var quantity = 2;
	quantity += 1;
	final total = subtotal(1_000, quantity);
	final mask = 0b1100_0101;
	println('$quantity × $item = ${total} credits');
	println('mask=$mask');
}
```

```text title="Output"
3 × notebook = 3000 credits
mask=197
```

The compiler infers `item` as `String`, `quantity` as `Int`, and `subtotal`'s return type from `unitPrice * quantity`.
Numeric literals accept `_` digit separators (`1_000`, `0xFF_00`, `1_250.5`) and `0b` binary prefixes (`0b1100_0101`).
Single-quoted strings interpolate variables with `$name` and expressions with `${expression}`.

[Example project](examples/basics/) · [Try in Playground](/playground/) · [Numbers](../reference/NUMBERS.md) · [Language support](../reference/LANGUAGE_SUPPORT.md)
