# Linting and rule groups

`haxeon lint` checks source files for unused imports, style cleanups, and correctness issues, and applies safe rewrites
with `--fix`. Rules are grouped into three presets:

- **`default`**: fast, stock-Haxe-safe syntax rules (`unused-imports`, `import-order`, `redundant-argument-name`,
  `function-lambda`, `resize-to-empty`).
- **`style`**: idiomatic Haxeon cleanups (`legacy-property`, `redundant-new`, `constructor-params`,
  `escaping-metadata`, `object-init-shorthand`, `single-arm-switch`, `result-try`, `prefer-final`,
  `redundant-boolean`).
- **`correctness`**: compiler-analyzed and binding checks (`unbound-local`, `unreachable`, `throw-non-exception`,
  `missing-import`, `shadowed-local`). `unreachable` is library-aware: executable packages root from
  `entry`, while library packages (no `entry`) root from every `public` API declaration and member-level `@:allow(...)`
  friend export so dead `private`/`internal` helpers are caught without flagging public library APIs. In `--workspace`
  mode, any remaining candidates lazily consult sibling manifests sharing a source root and dependent workspace
  manifests (such as test harnesses using `@:privateAccess`/`@:access` or cross-package subclasses).
- **`all`** (`--all` or `--only all`): `default` + `style` + `correctness` (excludes opt-in rules enabled individually
  via `--only RULE` or `[lint] enable = [...]`, and workspace-only `layering`, `split-packages`,
  `manifest-policy`, `unused-dependencies`, `undeclared-dependencies`).

Opt-in syntax and correctness rules can be enabled via `--only RULE` or `[lint] enable = [...]`:

- `no-unsafe-cast`: flags the untyped `cast expr`, also with a type written around it (`(cast expr : T)`), which is as
  unchecked and skips null safety. Write the checked `cast(expr, T)`, or `expr as? T`, which is null for another type.
  `--fix` leaves it alone, as that changes the value's type; the language server offers `expr as? T` as a quick fix for
  `(cast expr : T)` and for a local declared `Null<T>`, where `T` can be tested at run time as far as the sources tell.
- `object-initializer`: flags two or more field assignments right after `final x = new T(...);`, which `--fix` and the
  quick fix fold into `new T(...) {a = 1, b = 2}`. Left alone are comments and `#if` among them, a value that reads `x`,
  `scoped` locals, and a local annotated with a type other than `T`.
- `no-dynamic`: flags explicit `Dynamic` type annotations (including generic arguments like `Array<Dynamic>`).
- `no-untyped`: flags `untyped` expressions as well as `import Reflect;`, `using Reflect;`, and `Reflect.*` usage.
- `no-null-safety-off`: flags `@:nullSafety(Off)` (and `@:nullSafety(false)` on declarations).
- `disposable-interface`: flags classes declaring non-override `public function dispose():Void` (zero parameters)
  without implementing `std.Disposable` or `Disposable`. `--fix` adds `implements std.Disposable` to the class.
- `nan-comparison`: flags `== Math.NaN` and `!= Math.NaN` comparisons (advise `Math.isNaN(x)`), as well as
  self-comparisons (`x == x`, `x != x`, advising `x.isNaN()` / `x.isFinite()` for floats).
- `duplicate-branch`: flags identical `if`/`else if` conditions, identical `if`/`else` bodies, duplicate ternary
  branches (including chained ternaries duplicating the fallback), and self-assignments (`a = a`, `this.a = this.a`) on
  simple identifier/field paths.
- `math-round-overflow`: flags scaled `Math.round(x * 10^k) / 10^k` expressions that return 32-bit `Int` and overflow
  past `2^31 - 1` (advise `Float.roundTo(places)` or `Math.fround(...)`).
- `prefer-null-coalesce` (`--fix`): rewrites `x == null ? fallback : x` and `x != null ? x : fallback` to `x ?? fallback`.
- `prefer-safe-navigation` (`--fix`): rewrites `x == null ? null : x.m` to `x?.m` and `if (x != null) x.m(...);` to
  `x?.m(...);`.
- `single-declarator-per-var` (`--fix`): splits comma-chained local `var a = 1, b = 2;` / `final a = 1, b = 2;` into
  one declaration per statement (which also allows `prefer-final` to promote immutable bindings individually).
- `modern-function-type` (`--fix`): rewrites legacy arrow function types (`Void->R`, `A->R`, `A->B->R`) to
  parenthesized syntax (`() -> R`, `(A) -> R`, `(A, B) -> R`).
- `prefer-stdlib-methods` (`--fix`, skipped under `compat = ["haxe"]`): rewrites `.indexOf(x) >= 0` / `< 0` / `== -1` /
  `!= -1` to `.contains(x)` / `!.contains(x)` and `StringTools.startsWith/endsWith/trim/ltrim/rtrim/replace` to
  instance methods.
- `prefer-inline-final` (`--fix`): rewrites `static inline var` to `static inline final`.
- `redundant-optional-param` (`--fix`): rewrites `?x:Null<T>` to `?x:T` and `?x:T = nonNullDefault` to
  `x:T = nonNullDefault`.
- `redundant-same-package-import` (`--fix`): removes redundant `import pkg.Type;` inside `package pkg;`.
- `redundant-qualified-name` (`--fix`): shortens `pkg.Type` when `Type` is already imported without an alias and
  unshadowed by a local type declaration.
- `prefer-array-predicate-helpers` (`--fix`): rewrites `xs.filter(p).length == 0` / `> 0` / `.length` to
  `!xs.any(p)` / `xs.any(p)` / `xs.count(p)`.
- `prefer-std-comparison` (`--fix`): rewrites hand-rolled three-way sort comparators (`a < b ? -1 : a > b ? 1 : 0`) and
  overflow-prone subtraction comparators (`a - b`) in `.sort(...)` to `std.Comparison.compare(...)`.
- `prefer-map-key-value-iter` (`--fix` for safe `var/final v = m.get(k);` loops): flags `for (k in m.keys())` loops
  that look up `m.get(k)` without mutating `m` and rewrites safe loops to `for (k => v in m)`.
- `map-double-lookup`: flags `if (!m.exists(k)) { ... }` followed immediately by `m.get(k)` (advise binding
  `final v = m.get(k);` and checking null once).
- `redundant-else-after-jump` (`--fix`): removes redundant `else` / `else if` after an `if` branch ending in `return`,
  `throw`, `continue`, or `break`.
- `prefer-math-sqrt` (`--fix`): rewrites `Math.pow(x, 0.5)` to `Math.sqrt(x)`.
- `inline-array-contains` (`--fix` for string/int/bool literals): flags constant array literals passed directly to
  `.contains(...)` and rewrites literal lists to a `switch` expression.
- `orphaned-doc-comment`: flags consecutive `/** ... */` doc comments with no declaration between them.
- `unused-parameter`: flags unused non-`_` parameters on module/static/private functions and standalone class methods.
- `mutate-collection-during-iteration`: flags `.remove()` / `.clear()` / `.splice()` / `.pop()` / `.shift()` on a
  collection while iterating over it.
- `identity-ternary`: flags tautological `x == c ? c : x` and `x != c ? x : c` expressions.
- `consistent-control-braces` (`--fix`): flags unbraced `if`/`else`/`for`/`while` with nested control statements,
  multiline headers or bodies, or mixed braced/unbraced `if`/`else` chains.
- `mixed-logical-operators` (`--fix`): flags unparenthesized `&&` mixed directly with `||`, and multiline
  unparenthesized compound boolean conditions in ternaries, adding explicit parentheses.
- `no-private-access`: flags `@:privateAccess` (use `internal` visibility or typed accessors).
- `no-access-escape`: flags `@:access(...)` (use `internal` visibility or typed public APIs).
- `no-allow-escape`: flags `@:allow(...)` (use `internal` with `[package] friends` or an explicit public/narrow
  interface).
- `no-unwrap`: flags zero-argument `.unwrap()` calls (handle or propagate `Result` instead).
- `no-checked-cast`: flags `cast(expr, Type)` (prefer typed abstractions, `expr as? Type`, or `case x is Type:`).
- `no-nested-ternary`: flags nested/chained ternary expressions.
- `no-wildcard-import` (`--fix`): flags `import pkg.*;` and expands resolvable package/module wildcards into explicit
  `import` statements for referenced symbols.
- `no-chained-assignment` (`--fix` for pure literal RHS): flags `a = b = value;` and splits literal chains into separate
  assignment statements.
- `max-parameters`: flags non-extern functions with 8 or more parameters.
- `max-function-lines`: flags non-extern functions longer than 120 lines.
- `max-nesting-depth`: flags non-extern functions with control-flow nesting deeper than 5 levels (`else if` chains are
  flattened).
- `sentinel-extrema-literal`: flags magic extrema float literals (`1e300`, `1e30`, `1e9`, `1e12`, `1e18`) in favor of
  `Math.POSITIVE_INFINITY` / `Math.NEGATIVE_INFINITY`.

In an editor, a file's `[lint]` rules that have a safe rewrite show it as a quick fix. With `single-arm-switch` on, a switch whose
second arm is a `default:` with statements also offers an `if` with an `else`; the rule does not report that switch.

These typed rules also show in an open document as it is written, when its `[lint]` or its workspace's `[defaults.lint]`
enables them: `discarded-result`, `mutex-defer-release`, `no-typedef-mutation`, `shared-mutable-static`,
`throw-non-exception`, `unbound-local`, `unclosed-disposable` and `undisposed-field`. The editor reads them from the analysis
that gives the document its errors, and leaves out a rule that `[lint.excludeFilesByRule]` excludes the file from or that a
`// @lint:off RULE` comment turns off. The other typed rules run from the command line only.

With `throw-non-exception` on, an editor shows one diagnostic for each such `throw`: the lint finding, in place of the
compiler's warning [`W1010`](../reference/ERRORS.md#w1010-throwing-a-value-that-is-not-an-exception). If the
[warning settings](../reference/MANIFEST.md#warnings) raise `W1010` to an error, the error is shown instead. Where the rule
is off, by the manifest or by `// @lint:off`, the warning remains; it is turned off by the warning settings or
`@:noWarning`.

Pass `--all` to run all three groups, or select rules with `--only` and `--exclude`:

```sh
haxeon lint src/Main.hx
haxeon lint --all src/
haxeon lint --only style --fix src/
haxeon lint --only correctness --exclude unreachable src/
```

Configure project defaults in `haxeon.toml`:

```toml
entry = "Main"

[lint]
preset = "all"
disable = ["unreachable"]
```

A single file can suppress a rule (or group), typed or not, with a comment `// @lint:off RULE`, in `haxeon lint` and
in an editor alike. The example below follows
modern Haxeon conventions (constructor parameters, no `new`, postfix `?`, `final` locals, and arrow lambdas) and
passes `haxeon lint` with the `[lint]` configuration above:

```haxe
// @lint:off prefer-final: kept as var to demonstrate file-level suppression
function exampleCount():Int {
	var total = 1;
	return total;
}
```

This program follows modern Haxeon conventions and passes `haxeon lint src/Main.hx` with the `[lint]` config above:

```haxe
import std.text.ParseError;

enum QuantityError {
	Empty;
	BadNumber(cause:ParseError);
	NotPositive(value:Int);
}

class Order {
	public function new(public final item:String, public final quantity:Int) {}

	public function describe():String
		return '$quantity × $item';

	public static function parseQuantity(text:String):Result<Int, QuantityError> {
		if (text.trim().isEmpty())
			return Err(Empty);
		final value = Int.parse(text).mapErr(QuantityError.BadNumber)?;
		return value > 0 ? Ok(value) : Err(NotPositive(value));
	}

	public static function build(item:String, rawQuantity:String):Result<Order, QuantityError> {
		final quantity = parseQuantity(rawQuantity)?;
		return Ok(Order(item, quantity));
	}
}

function main():Void {
	final quantities = ["3", "0", "abc", ""];
	final descriptions = quantities.map(raw -> switch Order.build("notebook", raw) {
		case Ok(order): order.describe();
		case Err(Empty): "missing quantity";
		case Err(BadNumber(_)): 'not a number: "$raw"';
		case Err(NotPositive(value)): 'invalid quantity: $value';
	});
	for (line in descriptions)
		println(line);
}
```

```text title="Output"
3 × notebook
invalid quantity: 0
not a number: "abc"
missing quantity
```

For the full rule list and CLI flags, see the [CLI reference for `haxeon lint`](../reference/cli/test-quality.md#lint).

## Opt-in typed and workspace policy rules

- **`discarded-result`**: reports `std.Result` (or `Null<std.Result>`) values dropped in statement position or as a
  contextual-void lambda body. Assignments (`var r = f();`, `var _ = f();`, `_ = f();`), returns, `.unwrap()`, `switch`,
  and block-tail values are not flagged.
- **`unclosed-disposable`**: reports local variables initialized from freshly constructed or call-returned
  `std.Disposable` values that are never disposed (`dispose()` / `close()`, including inside `defer` or `scoped var`)
  and never escape (returned, stored in a field/array/map/object/enum, passed as an argument, aliased, thrown, or
  captured). Borrowed locals such as `var s = this.session;` are not flagged.

  A method or property that returns a handle its caller must not dispose of says so with `@:borrowed`, which takes no
  arguments. On a base class or an interface it also covers the overrides and implementations. A single local can be
  marked instead, where the callee cannot be:

  ```haxe
  class Document implements Disposable {
  	// ...
  	@:borrowed public var root(get, never):Null<Feature>;
  	// ...
  	@:borrowed public function feature(id:String):Null<Feature>
  		return features[id];
  	// ...
  }

  function main():Void {
  	final document = Document();
  	defer document.dispose();
  	final feature = document.feature("base"); // the document disposes of it
  	final root = document.root;
  	@:borrowed final active = document.activeFeature();
  	// ...
  }
  ```

  A local function that registers what it makes with an owner is marked the same way, once, instead of each local its calls
  initialize:

  ```haxe
  final owned:Array<Feature> = [];
  @:borrowed function make(name:String):Feature {
  	final made = Feature(name);
  	owned.push(made);
  	return made;
  }
  final hole = make("hole"); // whoever empties `owned` disposes of it
  ```

  A cast or downcast of a borrowed handle is borrowed too. Handing on a disposable field of a local (`return part.shape;`,
  `Result(part.shape)`) hands on what the local owns, so `part` is not flagged. If the field is `@:borrowed`, `part`
  still has to be disposed.
- **`undisposed-field`**: reports a stored instance field of a `std.Disposable` class that holds a `Disposable`, or a
  `Null`, `Array` or `Map` of one, and that the class's own `dispose()` never mentions. It catches the field added to such
  a class without a line in `dispose()`: without the call of `releaseLayers()`, `layers` is reported here.

  ```haxe
  class Panel implements Disposable {
  	final background = Texture("background");
  	final layers:Array<Texture> = [];
  	@:borrowed final theme:Texture; // the application disposes of it
  	// ...
  	public function dispose():Void {
  		background.dispose();
  		releaseLayers();
  	}

  	function releaseLayers():Void
  		for (layer in layers)
  			layer.dispose();
  }
  ```

  Any mention counts: a call, an argument, a loop, an assignment. `dispose()` also mentions what the methods and
  property accessors it uses on `this` or `super` mention. The rule does not check that the mention disposes of the
  value. A field that another owner disposes of, such as a reference back to a parent, is marked `@:borrowed`
  (`@:unowned` and `@:weak` are accepted too), also where a constructor declares it (`new(@:borrowed final theme:Texture)`).
  Classes that are not `Disposable`, are abstract or extern, or have no `dispose()` of their own are not checked.
- **`mutex-defer-release`**: type-aware rule that reports zero-argument `<receiver>.acquire()` calls on
  `std.thread.Mutex` instance receivers with no matching `<receiver>.release()` call in the same function or lambda
  body (including inside `defer`). Calls on `std.thread.Semaphore`, custom classes, or static `Foo.acquire()` helpers
  are not flagged.
- **`shared-mutable-static`**: reports each static, and each module-level `var` or `final`, that can keep state from one job
  for the next: a `var`, and a `final` whose type holds something that can change, such as an `Array`, a `Mutex` or a class
  with a `var` field. Types that cannot change are left alone: a `ReadonlyArray` or `ReadonlyMap` of them, a struct or a
  class with only `final` fields. A static that is shared by design says why, with `@:processWide("reason")` or
  `@:threadScoped("reason")`.

  For an immutable static that is too costly to make at startup, hold a `std.thread.Once<T>` rather than a nullable `var`.
  It makes the value once, even when several threads ask for it first, so the rule looks only at `T`: `Once<Config>` needs
  no annotation here, where `Once<Array<String>>` would be reported.

  ```haxe
  class Config {
  	public function new(public final name:String, public final words:ReadonlyArray<String>) {}
  }

  class Settings {
  	static final CONFIG = Once<Config>();

  	public static function config():Config
  		return CONFIG.get(() -> loadConfig());
  	// ...
  }
  ```

  See [Threads](../reference/THREADS.md#values-made-once) for what `Once` does when making the value fails.
- **`split-packages`**, **`manifest-policy`**, **`unused-dependencies`** and **`undeclared-dependencies`** (`--only RULE --workspace FILE [--layering FILE]`): check
  the manifests and packages of a workspace against the policies in its `[lint]` section. `unused-dependencies` reports
  declared path dependencies that no `.hx` file in a unit references (skipping units or dependencies with no `.hx` files
  and entries in `[lint] allowUnusedDependencies` per manifest or `[lint.allowUnusedDependencies]` in the workspace).
  `undeclared-dependencies` is its dual, reporting references (`import`, `using`, qualified types) to modules owned by
  another workspace unit that is reached only transitively rather than declared directly in `[dependencies]` (exempting
  entries in `[lint] allowUndeclaredDependencies` per manifest or `[lint.allowUndeclaredDependencies]` in the workspace).
  `[lint.deny]` says what is forbidden, and `[lint.allow]` which packages may do it all the same:

  ```toml
  [defaults]
  nullSafety = "strict"
  warningsAsErrors = true

  [lint]
  exclude = ["third_party", "vendor"]

  [lint.deny]
  split-packages = true
  null-safety-downgrade = true
  warnings-as-errors-opt-out = true
  unscoped-source-roots = true
  lint-disable = ["no-untyped"]
  missing-root-package = true
  cross-package-source-roots = true
  overlapping-source-roots = true
  redundant-package-dirs = true
  kebab-case-package-names = true
  redundant-defaults = true

  # Optional: leave it out when there are no exceptions.
  [lint.allow]
  null-safety-downgrade = ["legacy-pkg"]
  warnings-as-errors-opt-out = ["app"]
  unscoped-source-roots = ["ported-lib"]
  missing-root-package = ["app"]
  ```

  | `[lint.deny]` | Value | Forbids | Checked by |
  |---|---|---|---|
  | `split-packages` | boolean | A Haxe package with sources in more than one library; `true` when left out. | `split-packages`, `layering` |
  | `null-safety-downgrade` | boolean | `nullSafety` set below the workspace's default, or below `"strict"`. | `manifest-policy` |
  | `warnings-as-errors-opt-out` | boolean | `warningsAsErrors = false`. | `manifest-policy` |
  | `unscoped-source-roots` | boolean | `scopeSourceRoots = false`. | `manifest-policy` |
  | `lint-disable` | list | These rules in a manifest's `[lint]` `disable`, by name or by a group that holds one. | `manifest-policy` |
  | `missing-root-package` | boolean | A library that declares no `rootPackage`. | `manifest-policy` |
  | `cross-package-source-roots` | boolean | A `sourceRoots` entry outside the manifest's own directory. | `manifest-policy` |
  | `overlapping-source-roots` | boolean | Two library manifests whose resolved `sourceRoots` are identical or nested. | `manifest-policy` |
  | `redundant-package-dirs` | boolean | A scoped `sourceRoot` of a library with `rootPackage` containing a `<rootPackage>` directory of `.hx` files. | `manifest-policy` |
  | `kebab-case-package-names` | boolean | A manifest whose `[package] name` is not kebab-case (`[a-z][a-z0-9-]*`, no dots, underscores, or consecutive hyphens). | `manifest-policy` |
  | `redundant-defaults` | boolean | A setting that repeats its default, or the value the manifest inherits. | `manifest-policy` |

  `[lint.allow]` takes the same keys, each a list of package names, relative manifest paths or relative directories. An entry
  of its `split-packages` may also be the Haxe package that is split. An unknown key or a value of the wrong type in either
  table is an error.

  Any package manifest inside a workspace automatically inherits omitted `nullSafety`, `warningsAsErrors`, `target`,
  `closureParameters`, and `scopeSourceRoots` values from the enclosing workspace's `[defaults]` table. Explicit settings in a package's own
  `haxeon.toml` still override `[defaults]` for gradual migration, so a clean manifest repeats none of them.

  Older workspaces set these policies by camelCase keys of `[lint]`
  ([their new names](../reference/cli/test-quality.md#lint)). Those still work, but one policy set both ways is an error.

## Workspace lint defaults

`[defaults.lint]` in a `*.workspace.toml` enables rules or groups for every package below it, whether or not the package has a
`[lint]` section of its own:

```toml
[defaults.lint]
enable = ["no-unsafe-cast", "no-dynamic", "no-untyped"]
```

It takes a `preset` and a list to `disable` too, so a workspace can say `preset = "strict"` once and name what it leaves out. A
package's own `preset` replaces the inherited one, its `enable` adds rules (also one the workspace disables), and its `disable`
turns them off:

```toml
[lint]
disable = ["no-dynamic"]
```

One command then lints every file of the workspace, each with the rules of its own package, and another formats them. Both skip
the directories `[lint] exclude` names and the source files `excludeFiles` names:

```sh
haxeon lint --workspace example.workspace.toml
haxeon fmt --check --workspace example.workspace.toml
```

To keep a file out of one rule while the others still check it, list it under that rule:

```toml
[lint.excludeFilesByRule]
shadowed-local = ["kit/src/kit/Registration.hx"]
```

[Example project](examples/linting/) · [CLI reference for `haxeon lint`](../reference/cli/test-quality.md#lint)
