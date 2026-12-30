# Structs and value equality

Use a `struct` when assignment should copy the value instead of sharing an object reference. Unlike a `class`, assigning
`original` to `copy` gives `copy` its own fields, so changing `copy.column` leaves `original.column` at `5`.

Declare `implements Equatable` to use `==` and `!=` on a struct. Use `Hashable` when you also want to use that
value as a map key. With no explicit constructor, the compiler synthesizes a memberwise constructor from the declared
fields, and generates equality and hashing for `Cell` from its integer fields so a new cell with the same coordinates
finds the existing entry.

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
}

function main():Void {
	final original = Cell(2, 5);
	var copy = original;
	copy.column = 6;
	println(original.column);
	println(copy == original);

	final names:Map<Cell, String> = [original => "start"];
	println(names.get(Cell(2, 5)) ?? "missing");
}
```

```text title="Output"
5
false
start
```

Because structs copy on read, `var p = rows[i]; p.x++;` modifies a local copy rather than the array element — write
`rows[i].x++` to mutate in place. For numeric generic bounds (`Numeric`, `Signed`, `Integer`, `Floating`), see
[Language support](../reference/LANGUAGE_SUPPORT.md).

[Example project](examples/value-types/) · [Try in Playground](/playground/?sample=structs) · [Declared value equality](../reference/STRUCTURAL_EQUALITY.md) · [Native values and memory](../reference/NATIVE_MEMORY.md)
