# Declared value equality

Value equality is a capability declared through conformance. There is one equality for a type, selected consistently by
`==`, `!=`, `haxeon.Equality.equals`, containing conforming values, and maps keyed by `Hashable` values.

```haxe
struct Color implements Hashable { /* stored fields */ }
struct Record implements Hashable { /* stored fields */ }
```

`Equatable` supplies equality. `Hashable` extends `Equatable`. The compiler synthesizes the implementation when every
stored field supports the requested conformance; diagnostics identify the field that prevents synthesis. A handwritten
`equals(other:T):Bool` satisfies `Equatable`. A `Hashable` type with a handwritten equality must also provide
`hash():Int`, because a synthesized field hash might distinguish values that its equality considers equal. A custom
hash may also accompany synthesized equality.

Structs and enums with payloads need `Equatable` for `==` and `!=`. An enum with no payloads compares by case.
Even in a mixed enum, `shape == Dot` tests a case without arguments and needs no conformance. For a payload case,
`enum Shape implements Equatable { Dot; Circle(r:Int); }` makes `Circle(1) == Circle(1)` true. `Type.enumEq` is a
separate comparison: it compares the case and its arguments recursively, even when the enum declares its own `equals`.

Classes cannot conform to `Equatable` or `Hashable`; use a struct for value equality. Types held as values (`Class<T>`,
`Enum<T>`, `TypeValue<T>`) conform to both: two are equal when they are the same declaration. Class references
always compare by identity, and so do interface references, unless the interface extends `Equatable`. Only structs and
enums implement such an interface, and two of its values are equal when they are of one dynamic type and that type's
`==` holds; a struct field or array element of the interface type compares the same way in synthesized equality.
Anonymous structures and their typedefs are references too: `==` compares identity, as in Haxe, and they conform to
neither `Equatable` nor `Hashable`. A `Map` keyed by a structure therefore compares keys by identity, so a fresh literal
equal to a key does not find its entry; declare a struct for a key compared by value.
Explicit class methods named `equals` or `hash` do not change these rules. Generic value-capability bounds reject class
type arguments, and interface type arguments except
that an interface extending `Equatable` satisfies `Equatable` (not `Hashable`: hashing has no such dispatch). Nullable conforming values compare absent values with absence and otherwise use their element's
declared equality. Float equality follows IEEE rules (`NaN != NaN`, `0.0 == -0.0`); float hashes treat the two zero
representations alike.

`haxeon.Equality.equals` chooses the same implementation as `==` from its statically known argument type. When its
argument is genuinely `Dynamic`, the runtime dynamic equality path remains available. Reflection, dynamic values and
native escapes keep their required boxing and runtime handling.

`Diffable` is a separate opt-in for declaration-order field masks:

- `Diff.mask(before, after)` returns the bits for fields whose declared equality reports a change.
- `Diff.apply(target, before, after)` copies changed fields into `target` and returns those bits. Every destination field
  must be writable; the diagnostic names an immutable field.
- `Diff.assign(target, source, fields)` copies the fields whose bits are in `fields` from `source` into `target`, whatever
  their values, and returns `fields`: a partial value laid over defaults, as a widget lays its caller's style over its own
  (`LayoutStyle.overriddenBy`). The same writability rule applies.
- `Diff.bit(\Type.field)` and `Diff.all<Type>()` are compile-time constants. At most 32 stored fields are supported.
- `Diff.copy(value)` is only for mutable `Diffable` classes. Struct values already copy on binding.

Field numbering is an explicit contract for each type. [Key paths](KEY_PATHS.md) supply the typed field references used
by `Diff.bit`; the former string field-name form is removed. Use `Diff.mask(a, b) == 0` for content equality of
`Diffable` class snapshots. For synthesized equality, each field must support value equality. If a struct holds
a class reference, write `equals` yourself and compare that reference with `==`.

## Order

`Comparable` extends `Equatable` with an order. `std.Comparison.compare(left, right)` answers negative when `left` comes
first, positive when `right` does and 0 when they are equal; `Comparison.min`, `max` and `sort` use it, and so do ordered
collections.

```haxe
struct Version implements Comparable {
	public var major:Int;
	public var minor:Int;
	public function new(major:Int, minor:Int) {
		this.major = major;
		this.minor = minor;
	}
}

enum Priority implements Comparable { Low; Medium; High; }
```

The compiler writes the order. A struct compares its fields in the order they are declared, the first that differs
deciding; an enum compares its cases in the order they are declared, then a case's payload in order. `Int`, `Float`,
`Bool`, `String` and `Int64` are ordered as numbers, `false` before `true`, and strings by their code units with a prefix
first. A Float NaN comes after every number and equals itself, so a sort is total. A nullable value orders `null` first,
and a plain abstract orders as its representation. An enum without payloads is ordered without declaring it. A type may
write its own order, `compare(other:T):Int`, which a type with a handwritten `equals` must. A field or payload that has
no order (an array, a structure, a class) is an error where the order would be written; classes cannot conform.

