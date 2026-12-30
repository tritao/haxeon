# Declared value equality (structural comparison)

In Haxeon, value equality is declared explicitly through conformance rather than inferred from anonymous record shape.
One equality definition applies consistently across `==`, `!=`, `haxeon.Equality.equals`, containing conforming
values, and `Map` keys that require `Hashable`.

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

| Type | `==` / `!=` | `Equatable` | `Hashable` | `Comparable` | Notes |
| --- | --- | --- | --- | --- | --- |
| `struct` | Requires `Equatable` | Opt-in (synthesized or custom `equals`) | Opt-in (synthesized or custom `hash`) | Opt-in (declaration order or custom `compare`) | Value copy on binding; use for composite map keys. |
| Payload `enum` | Requires `Equatable` (except comparing against a nullary case) | Opt-in (synthesized or custom `equals`) | Opt-in | Opt-in (case order, then payload order) | `Type.enumEq` always compares case and arguments recursively. |
| Nullary `enum` | Case equality | Automatic | Automatic | Automatic | Cannot override `equals`, `hash`, or `compare`. |
| `Class<T>`, `Enum<T>`, `TypeValue<T>` | Same declaration | Automatic | Automatic | No | Types held as values compare by declaration identity. |
| `class` | Identity | No | No | No | Explicit `equals`/`hash` methods do not change `==` or map keys. |
| Anonymous structure / `typedef` | Identity | No | No | No | A fresh literal equal to a `Map` key will not match; use a `struct` for value keys. |
| Interface extending `Equatable` | Dynamic type match + that type's `==` | Yes (structs and enums only) | No (no virtual hash dispatch) | No | Struct fields and array elements of the interface type use the same rule in synthesized equality. |
| Ordinary `interface` | Identity | No | No | No | — |
| `Null<T>` | `null == null`; otherwise `T`'s `==` | Follows `T` | Follows `T` | Follows `T` (`null` first) | — |

Generic value-capability bounds reject class type arguments and ordinary interface arguments; an interface extending
`Equatable` satisfies `Equatable` (but not `Hashable`). Float equality follows IEEE rules (`NaN != NaN`,
`0.0 == -0.0`), while float hashing treats `-0.0` and `0.0` identically.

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

