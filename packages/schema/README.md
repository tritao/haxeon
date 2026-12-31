# HXON schemas and typed serialization · std.schema

## Round-trip a Haxeon struct

```haxe
import std.schema.Hxon;

struct Options {
    public final count:Int;
    public final title:String;
}

function main():Void {
    final text = Hxon.encode(new Options(3, "hello")).unwrap();
    final options = Hxon.decode<Options>(text).unwrap();
    println(options.title);
}
```

The encoded document has one root and literal attributes.

```hcl
Options {
  count = 3
  title = "hello"
}
```

Handle both Result branches for external data. The example uses unwrap for known inputs. Encoding produces a fresh document. Decoding evaluates the supplied fields, including references such as `Options.count`. A third argument to `Hxon.decode` supplies the evaluation context. The empty context provides no functions or suffixes.

## Schema authority

By default `Schema.derive<Options>()` reads the Haxeon type descriptor. A field is required unless it is nullable or has a default. A default written with literals and operators (`3 + 4`) is the schema's; one like `[]` is left to the decoder. Derivation recognizes String, Bool, Int, Float, arrays, nullable values and nested records. `derive` also needs a JSON schema of the type, so for a record that holds itself use `Schema.fromStruct(typeInfo<T>())`, as `Hxon.bindStruct` does. Nested records use the Record container rule. The generated codec checks their field types during typed decoding.

To use an authored schema instead, pass the same contract to both operations. This example uses a different root name and supplies a missing count from an expression.

```haxe
final schema = Schema.parse('schema "Flags" {
    block "Flags" {
        field "count" { type = "Int" default = 2 * 4 }
        field "title" { type = "String" }
    }
}').unwrap();
final flags = Hxon.decode<Options>('Flags { title = "demo" }', schema).unwrap();
final text = Hxon.encode(flags, schema).unwrap();
```

A runtime contract must fit the receiving Haxeon type. Unknown and missing fields are checked throughout the record tree. Defaults become explicit values in a new encoding. Use the document API to retain expressions, comments, spelling and source locations.

## Bind a block hierarchy

Use `Hxon.bind<T>(source, schema, context, path)` for a typed view of an editable document. The [house example](../document/examples/src/Main.hx) defines Building and Room structs for [house.hxon](../document/examples/house.hxon). Its context uses millimetres as the base length unit.

```haxe
final house = Hxon.bind<Building>(source, schema, context, path).unwrap();
final room = house.value.room[0];
println(room.header.labels[0]);
println(room.width.amount);
final inputs = house.model.dependencies("room.kitchen.width");
final owner = house.owner(inputs[0]);
final width = house.document.byId("a1")?.field("width");
if (width != null) {
    final updated = house.edit([{field: width, value: Number(10000, "length")}]).unwrap();
    println(updated.document.source);
}
```

| HXON | Haxeon field |
| --- | --- |
| Block kind, labels, optional ID | `header:BlockHeader` with `kind`, `labels`, `id` |
| Named attribute | Same name and corresponding value type |
| Measured number | `Quantity` with `amount:Float` in host base units and `dimension:String` |
| Omitted field with a default | Evaluated default, absent from the source |
| Optional field without a default | `Null<T>` |
| Permitted child kind such as room | `room:Array<Room>` in source order, empty when absent |

The schema must leave `header` free and give each child kind a distinct name separate from its attributes. The path callback assigns each block the prefix formulas name its fields by. Blocks may share one, such as several unlabeled layers, until a formula uses it: that is an error at the formula. `binding.key(block)` is the prefix of a block's results in `model`, `layer.core~2` for the second of several. It changes with their order, so give a block an ID when a host refers to it. The document retains sibling order across different kinds. Read direct references from `model.dependencies(key)` and use `owner(key)` to trace a field to its original block.

Treat the typed value as a snapshot. Mutating arrays does not update the document. Use `edit` for batches of existing text, boolean or numeric literals. Pass numeric amounts in the configured base unit. A 10000 mm edit to an 8m field writes 10m. Edits replace the whole value span, including any comments inside that expression. Formula and reference targets are rejected. Edit their driving inputs instead. The candidate is reparsed, validated, evaluated and decoded before success. On failure keep the original binding. Obtain fresh field handles after every successful change.

Persist `binding.document.source` to retain labels, IDs and formulas. Keep callbacks deterministic and the schema and path policy fixed across edits.

See [binding tests](tests/src/BindingTests.hx) for mixed children, repeated labels and rollback, and [the sky fixture](tests/src/SkyTests.hx) for a second domain.

## Bind several files

`Hxon.bindWithImports<T>(source, schema, context, path, resolve)` binds a document with [the files it imports](../document/README.md#import-files). `HxonDocument.openWithImports` and the `bindWithImports` of a generated schema class do the same. Errors name the file they are in. An `HxonSession` edits, tracks and undoes changes to all the files: its `source` is the main one and `document.document.files` has them all.

## Reference blocks

```hcl
block "wall" {
  field "assembly" { type = "reference:assembly" }
  field "path" { type = "List<reference>" required = false }
}
```

A field of type `reference:KIND` holds the ID of a block of that kind, and `reference` that of any block. Both bind to `String`, and accept `#ext-153` as well as `"ext-153"`. Validation fails when no such block exists. An `#id` in a field of another type, such as `String`, must name a block too, while a string there is only text.

## List the values of a field

```hcl
field "system" {
  type = "String"
  values = ["power", "water", "drainage"]
  default = "power"
  description = "What the pipe carries."
}
```

`values` lists the texts a `String` field allows, or each element of a `List<String>`. Another one is an error at its place in the source: `Wrong value of pipe.main.system: "watr" is not allowed, expected one of "power", "water", "drainage"`. A formula is judged by its result, and a literal default when the schema is read. A field without `values` allows any text.

`description` says what a field means. `schema.fieldRule("pipe", "system")` gives both to a panel or completion list, `values` as `Null<ReadonlyArray<String>>`. The language server shows them, and a generated schema class documents its members with them.

## Ask where a value comes from

```haxe
final origin = binding.fieldProvenance(block, "ceilingHeight");
switch origin {
    case Explicit(field): println('set at ${field.range().describe()}');
    case Inherited(field, scope): println('from the defaults ${scope.kind} at ${field.range().describe()}');
    case Contextual(_): println("from the host");
    case SchemaDefault(_): println("from the schema");
    case null: println("not set");
}
```

A block's own field wins, then the innermost `defaults KIND { }` around it, then the host's contextual defaults (`schema.withDefaults`), then the default in the schema. `origin.range()` is the assignment in its own file, `plans/house.hxon` or an imported one, and null for the last two. `origin.value()` is its expression and `origin.describe()` a line of text. `HxonDocument` has the same method, `HxonSession` puts the answer in the `provenance` of its inspector rows, and `schema.fieldProvenance` works without a binding.

## Incremental edits

Scalar and structural edits reuse the previous evaluator automatically. Use `updated.model.evaluatedKeys()` and `updated.model.reusedKeys()` to inspect work. In the house example a building width edit evaluates `building.width` and `room.kitchen.width`. The other four values are inherited, including a default depth. Changing a label that changes the host path creates new keys for that block and invalidates references to its old path.

Call `binding.refresh()` to apply changes to the host's registered units or functions without editing source. If a callback reads an external price and its identity is unchanged, explicitly invalidate each direct consumer, for example `binding.refresh(["inputs.cost"])`. The evaluator follows dependents automatically. Use the returned binding after success. Host state itself is outside the transaction.

For a parsed document without a typed binding, pass the previous evaluator as the fourth argument of `schema.validate(document, context, path, previous)`. An optional fifth argument lists keys to invalidate. The schema still checks every field, including cached values. Source edits still parse the candidate and reconstruct the complete typed projection. See [evaluation semantics](../expression/README.md#incremental-evaluation).

## Show HXON source

These work on a text as it is typed, whether or not it parses, and use no UI:

- `HxonCodeIndex` splits it into tokens and blocks: what to color, the block at an offset, the block an `#id` names.
- `HxonCodeHints` answers `hover` and `complete` at an offset from the schema (`HxonAssist`), in plain lines. Given the binding of
  the text (`HxonCodeHints.bind`), a hint also shows what a formula evaluates to and where a value comes from.
- `HxonSourceLinks` finds the file, line and column of an `#id`, in imported files too, and the `#id` a line belongs to.

The first two count Unicode codepoints, as text fields do; `HxonCodeIndex.toByteOffset` and `toCodepointOffset` convert to and from
the UTF-8 bytes of `HxonAssist`. The [`ui-hxon`](../ui-hxon/README.md) package builds an editor's state and a property inspector on them.

## Find every problem

`schema.validate` stops at the first error, as a program should. An editor wants all of them: `schema.diagnose(document, context, path)` returns an array of `Problem`, each with its file and bytes. It knows nothing of a host's own units, functions and paths, so it does not judge a value that depends on one missing from `context`. `Schema.diagnoseSchema(document)` does the same for a schema, and `Schema.ofDocument` reads one that is parsed already.

## Structural transactions

Use `binding.restructure` for batches of child insertions, subtree deletions and label changes. For example, the [house application](../document/examples/src/Main.hx) renames Living to Study and adds a room that uses the new name.

```haxe
final living = house.document.byId("b1");
if (living == null) throw Exception("Missing living room");
final expanded = house.restructure([
    Rename(living, 0, "Study"),
    Insert(house.document.roots[0], 'room "Guest" #b3 { width = room.study.width / 2 }')
]).unwrap();
final guest = expanded.document.byId("b3");
if (guest == null) throw Exception("Missing guest room");
final reduced = expanded.restructure([Delete(guest)]).unwrap();
```

All handles must come from the original snapshot of the batch. The returned binding has fresh handles. Keep previous snapshots for undo. Schema validation, evaluation and typed decoding must all succeed before a new binding is returned. A source change that would redirect an active schema default is rejected because the default belongs to the separate schema file.

* `Insert(parent, source)` appends one complete child block. Supply the final names of referenced blocks and write any desired ID in the header. IDs from the original tree cannot be recycled in that batch.
* `Rename(block, index, label)` replaces a zero-based label. The application's path callback determines which references need rewriting. Simultaneous name swaps work because surviving expressions refer to the original blocks by identity. Strings and comments are left alone.
* `Identify(block, id)` gives a block an ID, or replaces it together with every `#id` reference. IDs written as strings are not rewritten; in a reference field they then fail validation.
* `Delete(block)` removes a non-root subtree. A surviving reference into that subtree fails the transaction even if another block takes its name. Delete dependent blocks in the same transaction when appropriate.

See [source-level constraints](../document/README.md#edit-blocks). Scalar and structural batches are separate operations. Each successful structural edit rebuilds the typed snapshot. Generating new labeled source from a detached struct remains outside this API.

## Scope of the experimental record codec

The plain Hxon.encode and Hxon.decode profile accepts one unlabeled block with no header ID or child blocks. Nested structs use record literals. Field and record keys must be HXON identifiers. Supported numerics are signed 32-bit Int and finite Float. Arithmetic uses Float. Values carrying physical dimensions are rejected to prevent implicit unit loss. Project them into explicit base-unit fields as in the [house report](../document/examples/src/Main.hx).

The implementation specializes the existing compiler-generated JSON codecs at the concrete type. It uses JSON internally as an intermediate representation and checks the decoded field tree against a re-encoding because the generated reader can skip or supply fields. Budget for these extra conversions when processing large documents.

## General document validation

The [bootstrap](src/hxon.schema.hxon) describes the schema vocabulary. The schema label names the single allowed root kind. Block rules can specify an exact label count and permitted child kinds. A field defaults to required unless a default expression is supplied or required is false. Supported types are String, Bool, Float, Int, Any, Record, named dimensions such as `quantity:length`, and combinations of `List<T>` and `Null<T>`.

`reference` and `reference:KIND` are types too. A schema is one file without imports or `defaults` blocks.

Call `schema.validate(document, context, path)` with a prefix for each block. The callback receives a block after its label count check. Defaults evaluate when used in the consumer's context and leave source text untouched. Validation returns an evaluator or the first error. Use `schema.kinds()` and `schema.rule(kind)` to inspect the contract. Treat returned maps and arrays as read-only.

See the [codec tests](tests/src/CodecTests.hx) and [contract tests](tests/src/SchemaTests.hx).

### Incremental typed projection

A trusted consumer can use `binding.editProjected(changes, projector)` for scalar edits. HXON still parses the candidate and validates every schema field. The projector receives the new evaluator and must produce the same typed result as decoding the document, including all transitive changes in `evaluatedKeys()`. Return null for unsupported changes to invoke normal decoding. Share only immutable values. Structural edits always use the full decoder.
