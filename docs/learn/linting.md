# Linting and rule groups

`haxeon lint` checks Haxeon source files for unused imports, style cleanups, and semantic issues, and applies safe
automatic rewrites with `--fix`. Rules are organized into named groups:

- **`default`**: fast, stock-Haxe-safe syntax rules (`unused-imports`, `import-order`, `redundant-argument-name`,
  `function-lambda`, `resize-to-empty`).
- **`style`**: idiomatic Haxeon cleanups (`legacy-property`, `redundant-new`, `constructor-params`,
  `escaping-metadata`, `object-init-shorthand`, `single-arm-switch`, `result-try`, `prefer-final`,
  `redundant-boolean`).
- **`correctness`**: compiler-analyzed and binding checks (`unbound-local`, `unreachable`, `throw-non-exception`,
  `integer-text`, `missing-import`, `shadowed-local`).
- **`all`** (`--all` or `--only all`): `default` + `style` + `correctness` (excludes opt-in rules
  `module-namespace`, `object-initializer`, `shared-mutable-static`, `class-view`, `catch-exception`, `catch-string`,
  `unwrap-in-try`, `silent-catch`, `catch-cleanup-defer`, `no-unsafe-cast`, `no-dynamic`, `no-untyped`,
  `no-null-safety-off`, `disposable-interface`, `nan-comparison`, `duplicate-branch`, `mutex-defer-release`,
  `no-typedef-mutation`, `discarded-result`, `unclosed-disposable`, and workspace-only `layering`, `split-packages`,
  `no-compat`, `manifest-policy`).

Opt-in syntax and correctness rules can be enabled via `--only RULE` or `[lint] enable = [...]`:

- `no-unsafe-cast`: flags bare untyped `cast expr` not wrapped in `(cast expr : T)`.
- `no-dynamic`: flags explicit `Dynamic` type annotations (including generic arguments like `Array<Dynamic>`).
- `no-untyped`: flags `untyped` expressions as well as `import Reflect;`, `using Reflect;`, and `Reflect.*` usage.
- `no-null-safety-off`: flags `@:nullSafety(Off)` (and `@:nullSafety(false)` on declarations).
- `disposable-interface`: flags classes declaring non-override `public function dispose():Void` (zero parameters)
  without implementing `std.Disposable` or `Disposable`. `--fix` adds `implements std.Disposable` to the class.
- `nan-comparison`: flags `== Math.NaN` and `!= Math.NaN` comparisons (advise `Math.isNaN(x)`).
- `duplicate-branch`: flags identical `if`/`else if` conditions, identical `if`/`else` bodies, and self-assignments
  (`a = a`, `this.a = this.a`) on simple identifier/field paths.

Select or exclude rules and groups on the command line:

```sh
haxeon lint src/Main.hx
haxeon lint --all src/
haxeon lint --only style --fix src/
haxeon lint --only correctness --exclude unreachable src/
```

To configure defaults for an entire project, add a `[lint]` section to `haxeon.toml`. When neither `--only` nor
`--all` is passed on the command line, `haxeon lint` resolves `preset` (`"default"`, `"style"`, `"correctness"`, or
`"all"`), adds any rules or groups in `enable`, and removes any in `disable` (as well as any CLI `--exclude`):

```toml
entry = "Main"

[lint]
preset = "all"
disable = ["unreachable"]
```

A single file can suppress a syntax rule (or group) with a comment `// @lint:off RULE`. The example below follows
modern Haxeon conventions (constructor parameters, no `new`, postfix `?`, `final` locals, and arrow lambdas) and
passes `haxeon lint` with the `[lint]` configuration above:

```haxe
enum ParseError {
	Empty;
	NotPositive(value:Int);
}

class Order {
	public function new(public final item:String, public final quantity:Int) {}

	public function describe():String
		return '$quantity × $item';

	public static function parseQuantity(text:String):Result<Int, ParseError> {
		if (text.trim().isEmpty())
			return Err(Empty);
		final value = switch Int.parse(text) {
			case Ok(number): number;
			case Err(_): return Err(NotPositive(0));
		};
		return value > 0 ? Ok(value) : Err(NotPositive(value));
	}

	public static function build(item:String, rawQuantity:String):Result<Order, ParseError> {
		final quantity = parseQuantity(rawQuantity)?;
		return Ok(Order(item, quantity));
	}
}

function main():Void {
	final quantities = ["3", "0", ""];
	final descriptions = quantities.map(raw -> switch Order.build("notebook", raw) {
		case Ok(order): order.describe();
		case Err(Empty): "missing quantity";
		case Err(NotPositive(value)): 'invalid quantity: $value';
	});
	for (line in descriptions)
		println(line);
}
```

```text title="Output"
3 × notebook
invalid quantity: 0
missing quantity
```

[Example project](examples/linting/)

## Opt-in typed and workspace policy rules

- **`discarded-result`**: reports `std.Result` (or `Null<std.Result>`) values dropped in statement position or as a
  contextual-void lambda body. Assignments (`var r = f();`, `var _ = f();`, `_ = f();`), returns, `.unwrap()`, `switch`,
  and block-tail values are not flagged.
- **`unclosed-disposable`**: reports local variables initialized from freshly constructed or call-returned
  `std.Disposable` values that are never disposed (`dispose()` / `close()`, including inside `defer` or `scoped var`)
  and never escape (returned, stored in a field/array/map/object/enum, passed as an argument, aliased, thrown, or
  captured). Borrowed locals such as `var s = this.session;` are not flagged.
- **`mutex-defer-release`**: type-aware rule that reports zero-argument `<receiver>.acquire()` calls on
  `std.thread.Mutex` instance receivers with no matching `<receiver>.release()` call in the same function or lambda
  body (including inside `defer`). Calls on `std.thread.Semaphore`, custom classes, or static `Foo.acquire()` helpers
  are not flagged.
- **`manifest-policy`** (`--only manifest-policy --workspace FILE [--layering FILE]`): flags explicit downgrades or
  opt-outs across discovered `haxeon*.toml` manifests without requiring clean manifests to repeat defaults:

  ```toml
  [defaults]
  nullSafety = "strict"
  warningsAsErrors = true

  [lint]
  exclude = ["third_party", "vendor"]
  forbidNullSafetyDowngrade = true
  allowNullSafetyDowngrade = ["legacy-pkg"]
  forbidWarningsAsErrorsOptOut = true
  allowWarningsAsErrorsOptOut = ["app"]
  forbidScopeSourceRootsFalse = true
  allowScopeSourceRootsFalse = ["ported-lib"]
  requireRootPackage = true
  allowMissingRootPackage = ["app"]
  forbidCrossPackageSourceRoots = true
  forbidRedundantDefaults = true
  ```

  The last three keep packages uniform: a library declares its `rootPackage`, no manifest takes `sourceRoots` from outside
  its own directory, and none repeats a value it inherits.

  Any package manifest inside a workspace automatically inherits omitted `nullSafety`, `warningsAsErrors`, `target`, and
  `scopeSourceRoots` values from the enclosing workspace's `[defaults]` table. Explicit settings in a package's own
  `haxeon.toml` still override `[defaults]` for gradual migration. Allowlist entries match package names, relative
  manifest paths, relative directories, or relative path prefixes.

## Workspace lint defaults

`[defaults.lint]` in a `*.workspace.toml` enables rules or groups for every package below it, whether or not the package has a
`[lint]` section of its own:

```toml
[defaults.lint]
enable = ["no-unsafe-cast", "no-dynamic", "no-untyped"]
```

A package's own `preset` and `enable` add to the inherited rules; its `disable` turns them off:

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

[CLI reference for `haxeon lint`](../reference/cli/test-quality.md#lint)
