# Record updates

`value with { field: replacement, ... }` is a copy of a record with some fields replaced:

```haxe
final wide = size with {w: 1200};
final dark = settings with {theme: settings.theme with {dark: true}};
```

## Rules

- The record is a `struct` or an anonymous structure (usually through a typedef). A class instance, an abstract, `Dynamic`
  or a nullable value is an error: check a nullable value first.
- The record is evaluated once, before the replacements. They run in the order written, and none changes what is copied.
- Every field not named is copied. An optional field that is absent stays absent.
- A field must exist, be accessible and be named once. A replacement is checked against the field's type, with the type
  arguments of a generic record and null safety applied.
- A struct's `final` field can be replaced, since the copy is a new value. A field with a setter goes through it.
- The copy is shallow: a class instance or an array in a field is shared.
- `with {}` is a plain copy.

`with` is contextual. It starts an update only after a value and directly before `{`, so a local, field, parameter or method
named `with` keeps working, including the `size.with(w: 3)` a memberwise struct has.

The braces take `name: value`, as an object literal does, because the result is a new value. An
[object initializer](OBJECT_INITIALIZERS.md) takes `name = value`, because it assigns to the object it constructs.

## Implementation

The parser makes a `KRecordUpdate` row with the columns of a `KObjectInitializer`; a tree has `ObjectInitializer` with
`isUpdate`. `ExpressionTyper` lowers it to expressions the backends already have, so no IR, HashLink or Wasm code knows of it:

- A struct is copied to a temporary, which each replacement is stored in.
- A structure is held in a temporary, and an object literal reads the fields to keep from it.

In an `async` function a record is copied to its state slot before a replacement awaits.
