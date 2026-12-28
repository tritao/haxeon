# Structs and value equality

Use a `struct` when you want assignment to copy the value. Changing the copy's column leaves the original's own
column at 5.

Declare `implements Equatable` to use `==` and `!=` on a struct. Use `Hashable` when you also want to use that
value as a map key. The compiler generates equality and hashing for `Cell` from its integer fields, so a new
cell with the same coordinates finds the existing entry.

Generic structs and functions can constrain type parameters with the built-in numeric interfaces:
- `Numeric` — all integer and floating-point primitives (`+`, `-`, `*`, `/`, `%`, and `<`, `<=`, `>`, `>=`)
- `Signed` — signed integers and floats, adding unary negation (`-x`)
- `Integer` — signed and unsigned integers, adding bitwise and shift operators (`&`, `|`, `^`, `<<`, `>>`, `>>>`, `~x`)
- `Floating` — `Float` and `Float32`

A generic struct holds the numbers and structs it is given unboxed, with or without such a bound: `Vec2<Int>` is two `Int`s, and a
`Pair<Cell, Float>` a `Cell` and a `Float`. A struct cannot hold itself, through a type argument either.

```haxe
struct Cell implements Hashable {
	public var row:Int;
	public var column:Int;

	public function new(row:Int, column:Int) {
		this.row = row;
		this.column = column;
	}
}

struct Vec2<T:Numeric> {
	public var x:T;
	public var y:T;

	public function add(other:Vec2<T>):Vec2<T> {
		return Vec2(x + other.x, y + other.y);
	}
}

function clampValue<T:Numeric>(value:T, low:T, high:T):T {
	return value < low ? low : value > high ? high : value;
}

function lerp<T:Floating>(a:T, b:T, t:T):T {
	return a + (b - a) * t;
}

function main():Void {
	final original = Cell(2, 5);
	var copy = original;
	copy.column = 6;
	println(original.column);
	println(copy == original);
	final names:Map<Cell, String> = [original => "start"];
	println(names.get(Cell(2, 5)) ?? "missing");
	final a = Vec2(1.5, 2.5);
	final sum = a.add(Vec2(0.5, 1.5));
	println('${sum.x}, ${sum.y}');
	println(clampValue(15, 0, 10));
	println(lerp(10.0, 20.0, 0.25));
}
```

```text title="Output"
5
false
start
2, 4
10
12.5
```

[Example project](examples/value-types/)

[Declared value equality](../reference/STRUCTURAL_EQUALITY.md) and [native values and memory](../reference/NATIVE_MEMORY.md)
