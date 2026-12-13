# Object initializers

Status: implemented (2026-12-12). Replaces Haxe's `@:structInit` workaround with an explicit, type-independent construction syntax.

## Syntax

An object initializer follows a `new` expression with a brace-enclosed, comma-separated list of field assignments:

```haxe
var style = new LayoutStyle {
    padding = Insets.all(8),
    childGap = 12,
    visible = true
};

var button = new Button("Save") {
    disabled = true
};

var box = new Box<Int>(1) {
    label = "count"
};
```

- Parentheses are optional when the constructor takes no arguments: `new T { a = 1 }` is equivalent to `new T() { a = 1 }`.
- Entries are `field = expr`, separated by commas (a trailing comma is allowed, and `haxeon fmt` drops it; an empty `{}` is allowed).
- Uses `=` rather than `:` so the syntax reads as property/field assignments and stays visually distinct from anonymous structure literals (`{ a: 1 }`) and named arguments (`new Rect(a: 1)`).
- Unambiguous with unparenthesized `switch new T() { case ... }`: after `new T(...)`, `{` opens an object initializer only when it is `{}` or starts with `name =`.

## Semantics

An object initializer is pure syntactic sugar in the typer. It desugars to a block expression:

```haxe
{
    var __init = new T(args);
    __init.field1 = expr1;
    __init.field2 = expr2;
    __init;
}
```

- **Order of evaluation:** `new T(args)` runs once, then each `field = expr` executes left-to-right in the order written.
- **Ordinary assignment rules:** Each `field = expr` goes through the normal field/property assignment typer:
  - Property setters (`(default, set)`) are invoked normally (e.g. `LayoutStyle`'s `assigned` bitmask setters).
  - Read-only / `final` / private / nonexistent fields produce the standard assignment errors.
  - Expected types flow from each field's declared type into `expr`.
- **Duplicate fields:** Assigning the same field more than once in the same initializer is a compile error.
- **Works for both classes and structs:** Structs are initialized in a temporary local and returned by value, so every setter mutates the new struct before it is yielded.
- **No metadata, no IR changes:** Because it desugars to `TBlockExpression` during typing, no new IR opcodes or runtime support are needed.

## Relationship to named arguments and `with`

[NAMED_ARGUMENTS.md](NAMED_ARGUMENTS.md) covers function/constructor parameters, struct memberwise initializers (`new Rect(x: 0, width: 10)`), and copy-with-update (`r.with(width: 20)`). Object initializers complement them for post-construction property/setter configuration in any order and for combining required constructor arguments with optional properties.
