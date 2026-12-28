# HXON documents in the UI · haxeon.ui.hxon

What an application needs to show and edit HXON documents with [`haxeon-ui`](../ui/README.md) and
[`haxeon-schema`](../schema/README.md). It is a package of its own because neither of those depends on the other.

| Type | Use |
| --- | --- |
| `HxonSchemaInspector` | Rows of a `PropertyInspector` for the fields of a block, made from its schema |
| `HxonSchemaFieldPolicy` | Which fields those are, how they read, and what an edit does |
| `HxonCodeState` | What a source editor remembers: hover, completion, go to definition, the line in focus |
| `HxonCodeColors` | Syntax colors for a `TextField`'s `paintRunProvider` |

## Inspect a block

```haxe
final policy = new HxonSchemaFieldPolicy(binding.schema, binding.document, binding.model, binding.context,
	block -> binding.key(block) ?? "", (block, name, rule, value) -> {
		final written = HxonSchemaInspector.toExpressionValue(rule, value);
		return apply(block, name, written);
	});
policy.onReset = (block, name, _) -> removeField(block, name);
final rows = HxonSchemaInspector.blockDescriptors(block, policy);
return HxonSchemaInspector.render(rows, options: {label: "Panel"});
```

A quantity is a number with its unit, `values` a dropdown, and `reference:KIND` a dropdown of the document's blocks of that kind. A
row says when its value comes from `defaults`, the schema or a formula. The policy's hooks change any of that for one field, and a
hook left null keeps what the schema says.

## Tests

```sh
haxeon test --project packages/ui-hxon
```

They build no window, but link UI's native libraries, so they need the `vendor/nativekit` submodule.
