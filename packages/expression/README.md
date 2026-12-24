# HXON expressions · std.expression

The evaluator accepts named expression trees from any source. Each evaluator represents one snapshot. Call `update` with the complete next set of expressions to reuse valid results from that snapshot.

```haxe
import std.expression.Context;
import std.expression.Evaluator;
import std.expression.Expression;

final inputs:Map<String, Expression> = [
    "side" => Decimal("2", "m"),
    "double" => Binary("*", Decimal("2", ""), Path(["side"]))
];
final context = new Context();
context.units.set("m", {factor: 1000.0, dimension: "length"});
final model = new Evaluator(context, inputs);
final value = model.resolve("double").unwrap();
final refs = model.dependencies("double");
```

The result is 4000 base units of length and the direct reference is side. Dependencies reflect visits in evaluation order and can repeat. The evaluator memoizes successful bindings, checks cycles and caps recursive depth at 128. Numbers retain their spelling until evaluation as Float. Addition and subtraction require matching dimensions. Products require a scalar operand. Division supports scalar divisors and same-dimension ratios.

`Binary` also takes the comparisons `==`, `!=`, `<`, `<=`, `>` and `>=`, and `&&` and `||`. `Not` and `Conditional` complete them. Both sides of a comparison must be numbers of one dimension, texts or booleans, and texts and numbers have an order. Null equals only null. A comparison of a length with a plain number is an error, not false. `&&`, `||` and `Conditional` evaluate only what the result depends on, so `dependencies` lists only what was visited, while `expression.visit` walks every branch. See [the rules](../document/DESIGN.md#comparison-and-logic).

`Reference("ext-153")`, written `#ext-153`, evaluates to its ID as text; whether anything has that ID is for the host to check, and `expression.visit` finds every one.

Context starts empty. Suffixes supply a scale and dimension. A named function receives evaluated arguments and returns a Result. Register only trusted callbacks that report errors through Err. The host remains responsible for callback cost and side effects. This library supplies no ambient file, network or process access.

## Incremental evaluation

Continuing the example, update the width without invalidating the old evaluator.

```haxe
inputs.set("side", Decimal("3", "m"));
final updated = model.update(inputs, context);
final revised = updated.resolve("double").unwrap();
println(updated.evaluatedKeys().join(", "));
```

The revised value is 6000. The keys evaluated are side and double. The previous evaluator still resolves double to 4000.

* `update(inputs, context, invalidate)` takes the entire input map. Missing keys are removed. Omitting context uses the previous registry snapshot. Pass the current host context to pick up changes to registered functions and unit definitions.
* `evaluatedKeys()` lists successful fresh evaluations in completion order. `reusedKeys()` lists inherited cache entries even before they are read. Unresolved new inputs appear in neither list until resolved. Errors never enter the result cache.
* A changed expression, removed key or changed capability invalidates its previous transitive users. A change to a function's captured state is invisible to function identity. Pass affected keys in the optional invalidate array, for example `model.update(inputs, context, ["cost"])`.
* Treat expressions, returned values and callback arguments as immutable. Construct a new expression to change a collection. The top-level binding map and unit and function registries are copied. Nested arrays, records and closures may be shared across snapshots. Use deterministic callbacks without side effects. External effects cannot be rolled back.

The update compares syntax structurally and walks the old dependency graph. This still scans the model. The saving comes from skipping clean evaluations and their callbacks. The [regression tests](tests/src/EvaluationTests.hx) count actual calls and cover dependency rewiring, deletion, cycles, nested values, capability changes and a 2,000-field workload.
