# HXON · Haxeon Document Language

HXON uses one declarative syntax for independent domain languages. Documents use `.hxon` and schemas use `.schema.hxon`. These experimental packages are unpublished. The public namespaces work through local dependencies ahead of any standard library promotion.

| API | Provides | Local package |
| --- | --- | --- |
| `std.document` | Parsing, persistent IDs and atomic text replacements | `haxeon-document` |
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

## Edit a snapshot

```haxe
import std.document.Document;

final before = Document.parse('room "Living" #ab { width = 4m /* measured */ }').unwrap();
final width = before.roots[0].fields[0];
final after = before.edit([{field: width, text: "4500mm"}]).unwrap();
println(after.source);
```

Handle the Result error branch for user input. Parse errors carry a message and UTF-8 byte offset. Look up an explicit identity with `byId("ab")`. Treat arrays and maps as read-only views. Direct mutation bypasses the source and indexes.

Each edit replaces an entire expression, including comments within its range. Leading and trailing comments outside the range survive. Omit trailing trivia in replacement text. The implementation parses each replacement independently and the combined candidate once. Obtain fresh field handles from that result before editing again. Validate the candidate before committing it to an application's history.

## Edit blocks

Use [Binding.restructure](../schema/README.md#structural-transactions) for schema-checked edits. The lower-level `document.restructure(changes, path)` returns a syntax snapshot and requires the same stable block naming policy as the evaluator. It cannot validate domain rules, schema defaults or new references on its own. Use a unique prefix for each block, derived from stable header data. Avoid offsets and array indexes in paths.

Each inserted source fragment must start at the block kind and end at its closing brace. Insertions append in request order. Deletion removes the block and its otherwise empty line when possible. Comments inside a deleted block disappear with it. Trailing comments outside it survive.

Use `Move(block, parent)` to append an identified non-root subtree to another parent. The bytes from its kind through its closing brace travel with it. Surrounding comments stay at the original location. You can delete its old parent in the same transaction. Both handles must belong to the original document, and edits inside a moving subtree require a separate transaction.

Existing references have the form `prefix.field`. When the prefix changes, only its identifier tokens are replaced. Rewrites that require a different number of path segments or names outside the path grammar are rejected. Label changes that leave the host path stable can use arbitrary string text.

`document.format()` normalizes indentation of lines beginning with block headers, field names and closing braces. It preserves expressions, line breaks and comments. `problem.describe(source)` reports a one-based line and Unicode code-point column alongside the original byte offset.
