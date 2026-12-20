# Values and functions

Use `final` for a binding you assign once and `var` for a binding you can reassign. Here the initializer gives
`item` the type `String` and `quantity` the type `Int`. The function declares the types of its parameters and
the compiler infers its return type from the multiplication.

Integer literals accept `0b` binary prefixes (`0b1010_0110`) as well as decimal and `0x` hexadecimal, and any numeric
literal can use `_` between digits for readability (`1_000`, `0xFF_00`, `1_250.5`). `Float32` provides single-precision
constants (`Float32.PI`, `Float32.MAX`, `Float32.NaN`) and methods (`abs`, `min`, `max`, `clamp`, `floor`, `ceil`,
`round`, `truncate`, `isNaN`, `isFinite`, `toFloat`, `toInt`).

Use single quotes for string interpolation. Write `$name` for a variable and `${expression}` for an expression.
A program starts at `main`.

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
	final scale:Float32 = (1.75:Float32).clamp((0.0:Float32), (1.5:Float32));
	println('$quantity × $item = ${total} credits');
	println('mask=$mask scale=${scale.round().toInt()}');
}
```

```text title="Output"
3 × notebook = 3000 credits
mask=197 scale=2
```

[Example project](examples/basics/)

[Language support](../reference/LANGUAGE_SUPPORT.md)
