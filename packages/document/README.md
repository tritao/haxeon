# HXON · Haxeon Document Language

HXON uses one declarative syntax for independent domain languages. Documents use `.hxon` and schemas use `.schema.hxon`. These experimental packages are unpublished. The public namespaces work through local dependencies ahead of any standard library promotion.

| API | Provides | Local package |
| --- | --- | --- |
| `std.document` | Parsing, persistent IDs, `#id` references, imports, formatting and atomic text replacements | `haxeon-document` |
| [`std.expression`](../expression/README.md) | Syntax values, references, evaluation and host capabilities | `haxeon-expression` |
| [`std.schema`](../schema/README.md) | Typed block bindings, record codecs, contracts, defaults and validation | `haxeon-schema` |

See the [design and grammar](DESIGN.md), [house](examples/house.hxon), [runtime schema](examples/house.schema.hxon) and [host application](examples/src/Main.hx).

## Try the house

From the repository root with a built Haxeon toolchain, run

```sh
scripts/haxeon run --project packages/document/examples/haxeon.toml
for package in document expression schema; do
  scripts/haxeon test --project packages/$package/haxeon.toml
  scripts/haxeon test --project packages/$package/haxeon.toml --target wasm32
done
```

The example [binds a typed Building and its rooms](../schema/README.md#bind-a-block-hierarchy) and edits a building width from 8000mm to 10m. The kitchen formula stays intact and evaluates to 5000 mm from an initial 3000 mm. The host chooses how to name rooms and convert metres to millimetres. The schema declares what each block can contain. The example serializes the two widths as a typed KitchenReport and reads it back.

## Write a document

```
import "catalog/assemblies.hxon"

Building "Casa" {
  defaults space { ceilingHeight = 2650mm }
  wall "North" #north-wall { assembly = #ext-153 color = "#41484D" }
  space "Bedroom" { bounds = [#north-wall, #east-wall] }
  space "Hall" { ceilingHeight = 3m }
}
```

* An `#id` has letters, digits, `-` and `_`. Only blocks that something refers to, or whose identity a host keeps, need one.
* `#north-wall` as a value refers to the block. `document.references` lists these tokens with their ranges, `referenceAt(file, offset)` finds the one under a cursor, `byId` its target and `referencesTo(id)` all its uses.
* `defaults KIND { ... }` gives fields to the blocks of that kind around it that do not set them. `block.field(name)` is what a block sets, `block.inherited(name)` what it takes.
* Fields and blocks can share a line. Spaces separate them, not commas.

## Calculate values

```
stair "Main" {
  risers = 17
  steep = stair.main.rise / stair.main.going > 0.7
  width = if (stair.main.public && !stair.main.steep) 1200mm else 900mm
  treads = [
    "oak",
    "ash",
  ]
}
```

Formulas have arithmetic, list `+` and `-`, comparisons (`==`, `!=`, `<`, `<=`, `>`, `>=`, `in`), `&&`, `||`, `!` and `if (condition) a else b`, plus scoped `let name = expr` local bindings at file or block scope. They compare a length with a length, not with a number. Only the branch or operand the result depends on is evaluated. See [the rules](DESIGN.md#comparison-and-logic).

## Import files

```haxe
final files = ["catalog/assemblies.hxon" => 'assembly #ext-153 { }'];
final merged = Document.parseWithImports(source, path -> {
    final text = files.get(path);
    return text == null ? Err("no such file") : Ok(text);
}).unwrap();
```

The host supplies each file's text, from disk, memory or a bundle, and decides which paths it allows: a path may start with `..`. The result is one tree whose blocks name their `file`. Edits change the file they fall in, so save every file of `merged.files` whose text changed, and compare snapshots with `sameText`. `Document.parse` only lists the directives in `imports`. See [the rules](DESIGN.md#imports).

## Edit a snapshot

```haxe
import std.document.Document;

final before = Document.parse('room "Living" #ab { width = 4m /* measured */ }').unwrap();
final width = before.roots[0].fields[0];
final after = before.edit([{field: width, text: "4500mm"}]).unwrap();
println(after.source);
```

Handle the Result error branch for user input. Parse errors carry a message, the UTF-8 byte offset and length of the token it is about, and its file. Look up an explicit identity with `byId("ab")`. Treat arrays and maps as read-only views. Direct mutation bypasses the source and indexes.

Each edit replaces an entire expression, including comments within its range. Leading and trailing comments outside the range survive. Omit trailing trivia in replacement text. The implementation parses each replacement independently and the combined candidate once. Obtain fresh field handles from that result before editing again. Validate the candidate before committing it to an application's history.

## Edit blocks

Use [Binding.restructure](../schema/README.md#structural-transactions) for schema-checked edits. The lower-level `document.restructure(changes, path)` returns a syntax snapshot and requires the same stable block naming policy as the evaluator. It cannot validate domain rules, schema defaults or new references on its own. Use a unique prefix for each block, derived from stable header data. Avoid offsets and array indexes in paths.

Each inserted source fragment must start at the block kind and end at its closing brace. Insertions append in request order. `Identify(block, id)` gives a block an ID, or replaces the one it has together with every `#id` reference to it. IDs written as strings stay as they are. Deletion removes the block and its otherwise empty line when possible. Comments inside a deleted block disappear with it. Trailing comments outside it survive.

Use `Move(block, parent)` to append an identified non-root subtree to another parent. The bytes from its kind through its closing brace travel with it. Surrounding comments stay at the original location. You can delete its old parent in the same transaction. Both handles must belong to the original document, and edits inside a moving subtree require a separate transaction.

Existing references have the form `prefix.field`. When the prefix changes, only its identifier tokens are replaced. Rewrites that require a different number of path segments or names outside the path grammar are rejected. Label changes that leave the host path stable can use arbitrary string text.

`document.format()` rewrites every file in the one canonical layout. A block of up to three fields that fits in 100 columns and holds no comment takes one line. Any other has one item a line, two spaces deeper. Comments, single blank lines and the spelling of expressions stay, but for a trailing comma on the line of its closing bracket. [`haxeon fmt`](../../docs/reference/cli/test-quality.md#fmt) does the same to `.hxon` files, and the language server to open ones.

## Find a place in the source

`block.range()`, `field.range()` and `block.idRange()` give a `SourceRange`: the file with half-open bytes, `from()` and `to()` as one-based lines and code-point columns, and `describe()` as `catalog/walls.hxon:3:5`. `file.position(offset)` converts one offset. `problem.describe(source)` reports a one-based line and Unicode code-point column alongside the original byte offset, after the name of an imported file.
