# Test & quality

## test

`haxeon test` builds the project's tests and runs them: a package keeps them in a project of their own,
`tests/haxeon.toml` (or `tests/haxeon.json`) beside its manifest. When that project names no entry, the command finds
the functions its sources mark `@:test` and runs them with `std.test` ([TESTS.md](../TESTS.md)): `-- --filter TEXT`
runs those whose `module.function` holds the text. A project that names an entry runs it, and it exits with a status
other than 0 when a test fails. Run in that `tests` directory, it runs the tests project itself. It takes the
options of `run`, `--watch` included (the tests run again after each edit), passes the arguments after `--` to the tests,
and exits with 0 when they pass and 1 when they fail. `haxeon workspace test` runs the tests of many projects at once,
caching passing runs.

## fmt

`haxeon fmt` uses Haxeon's built-in lossless formatter. It rewrites files by
default, while `--check` reports files that would change; a directory stands for
the `.hx` and `.hxon` files under it. Use `--stdin` for editor or pipeline integration; a path
after it, which need not exist, says what the input is (`--stdin house.hxon`).

The exit status is 0 when every file is formatted, 1 when `--check` finds one that is not, and 2
when a file cannot be formatted: the message says why, with the line and column in an HXON document.

A `.hxon` file is an [HXON](https://github.com/tritao/haxeon/blob/main/packages/document/README.md) document, which has one layout and no settings. Each file is
formatted by itself: what it imports is not read.

The style of Haxeon sources comes from the project: the nearest `format` section above a file, else
tabs and 120 columns. From the file's directory upwards, a manifest (`haxeon.toml`)
with a `format` section decides, then a
[workspace file](build-run.md#workspace) (`NAME.workspace.toml`, preferring TOML over
legacy `NAME.workspace.json`) in the same directory
with one, then the parent directory's. So a package's tests manifest without a `format`
section takes the package's, and a source no such manifest encloses (a workspace's tools
or docs) takes the workspace's. Two workspace files of the same format in one directory
with different settings are an error. `haxeon fmt`, `haxeon lint --fix` and the language server all read
it (the language server ignores an editor's tab settings), so a file formats the same
everywhere.

```toml
[format]
indent = "spaces"
indentWidth = 2
lineWidth = 100
```

(`"format": {"indent": "spaces", "indentWidth": 2, "lineWidth": 100}` in a legacy `.workspace.json` file.)

`indent` is `tabs` or `spaces`, `indentWidth` the width of one level (the columns
a tab counts for), `lineWidth` the column limit; every key is optional and an
unknown key or bad value is an error. The formatter accepts any source that lexes
and whose brackets balance, including Haxe that Haxeon's compiler does not support
yet, and refuses output that changes a token or a comment's text, but for one comma:
an object literal, object initializer or structure type ends at its last field, so
the comma written after it (`{x: 1, y: 2,}`, `new T {a = 1,}`) is dropped, on one
line or many. A comma before `]` or `)` is kept as written, and so is one with a
`#if` line between it and the brace. A file that must
keep its layout says `@formatter:off` in a comment; without `@formatter:on` the
rest of the file is kept as written.

```sh
haxeon fmt src/Main.hx
haxeon fmt --check src/Main.hx
cat src/Main.hx | haxeon fmt --stdin
haxeon fmt --check content/house.hxon
haxeon fmt --check --workspace demo.workspace.toml
```

`--workspace FILE` formats, or with `--check` reports, every file [`haxeon lint --workspace`](#lint) lints: each `.hx` file
below the workspace file's directory that its `[lint]` section does not leave out, and each `.hxon` document beside them. PATHs after it narrow the run to the files
they name or hold.

## lint

`haxeon lint` reports imports a file never uses and exits with 1 when it finds any;
`--fix` removes them and reformats a file that was formatted before. Imports resolve
against the `sourceRoots` of each `--manifest`. A wildcard, a module that does not
resolve, an alias of another type and an abstract with implicit conversions are
never reported, since removing them could change what the file means. Enum imports
are used through their constructors.

It also reports runs of imports that are not in order, and `--fix` sorts them by path
(ASCII, so `compiler.Compiler` sorts before `compiler.ffi.hxi.HxiAbi`). A run is
consecutive import lines; a blank line, a comment, a `#if` line, a `using` or an
import sharing its line with other code ends it, so groups stay where they are. A
later import of a name wins, so a run where two imports make the same short name
visible (module imports count every type the module declares), or with a package
wildcard, keeps its order and is not reported.

It reports a call argument written `name: name`, which `name:` says (rule
`redundant-argument-name`), and `--fix` shortens it. An object literal's
`{name: name}` and an argument that passes anything else are left alone.

It reports `values.resize(0)` (rule `resize-to-empty`), and `--fix` writes it
`values.truncate(0)`: `truncate` shortens any array, and `resize` is for growing one,
so an array is emptied one way whatever its element type. A `resize` to any other
length may grow the array and is left alone.

It reports a lambda written `function(...)` that an arrow can write (rule
`function-lambda`), so a lambda has one form, and `--fix` writes it as one:
`function(x) return x + 1` becomes `x -> x + 1`. A lambda with a return type
(`function(x):Int ...`) or a rest parameter keeps the `function` form, which is the
only one that can say either, and a named local function is a declaration. An
arrow's block returns the value of its last expression, where a `function` block
drops it, so `--fix` converts a block that ends in an expression only where its
types show that changes nothing: the lambda's type returns Void (a callback of
`Int->Void`), or the expression is itself Void. It asks the typed tool below for
that. One the types do not settle, such as `var f = function() { list.push(x); }`
(`push` returns the new length), stays reported: give it a type, or write the
arrow by hand.

`--only RULE[,RULE...]` runs named rules or rule groups (repeatable, comma-separated), `--all` is shorthand for
`--only all`, and `--exclude RULE[,RULE...]` removes named rules or groups from the selected set:

- **`default`**: the five fast, stock-Haxe-safe syntax rules (`unused-imports`, `import-order`,
  `redundant-argument-name`, `function-lambda`, `resize-to-empty`).
- **`style`**: idiomatic syntax cleanups (`legacy-property`, `redundant-new`, `constructor-params`,
  `escaping-metadata`, `object-init-shorthand`, `single-arm-switch`, `result-try`, `prefer-final`,
  `redundant-boolean`).
- **`correctness`**: compiler-analyzed and binding checks (`unbound-local`, `unreachable`, `throw-non-exception`,
  `missing-import`, `shadowed-local`).
- **`all`**: `default` + `style` + `correctness` (excludes opt-in rules `module-namespace`, `object-initializer`,
  `shared-mutable-static`, `class-view`, and workspace-only `layering`).
- **`strict`**: `all` + the opt-in safety and idiom rules that need no choice from a project, such as `no-dynamic`,
  `no-unsafe-cast`, `catch-exception`, `object-initializer` and `prefer-null-coalesce` (`haxeon lint --help` lists them). Limits
  of size (`max-parameters`) and rules that follow from a project's conventions (`module-namespace`, `no-unwrap`,
  `unused-parameter`) stay opt-in.

When neither `--only` nor `--all` is passed on the command line, an optional `[lint]` section in the nearest
`haxeon.toml` configures `preset` (`"default"`, `"style"`, `"correctness"`, `"all"`, or `"strict"`), `enable`, and `disable`
(default preset: `"default"`):

```toml
[lint]
preset = "all"
enable = ["shared-mutable-static"]
disable = ["throw-non-exception"]
```

A file turns a rule (or group) off for itself with a line `// @lint:off RULE`, whether the rule reads syntax or
types, in `haxeon lint` (`--fix` included) and in an editor. The line may say why after a
colon: a test whose subject is the `function` form keeps it that way.

These five `default` rules read syntax only and run when no `[lint]` section overrides them.

The opt-in rule `shared-mutable-static` reads the types of statics, and runs only when
`--only shared-mutable-static` or `[lint]` `enable` names it: it is for code a process runs job after
job, or on several threads at once, such as a server or a compiler, where whatever a
static holds outlives the job that put it there.

```bash
haxeon lint --only shared-mutable-static src
```

```text
src/Cache.hx:4: static var hits can keep state from one job for the next: move it into an object the job owns, or say why it may be shared with @:processWide("reason") or @:threadScoped("reason")
```

It names each static that can change: a `static var` (or a module-level `var`)
with storage, and a `static final` (or module-level `final`) whose type holds
something that can change: a collection or buffer (`Array`, `Map`, `StringBuf`), a
`Mutex`, or an object with a `var` field, itself or through its fields. An `inline`
constant, an object with only `final` fields of such types, a property without storage
(`(get, never)`), and a `final` declared read-only (`ReadonlyArray`, `ReadonlyMap`),
which its owners share and cannot write into, are not named. Nor is a
`std.thread.Once<T>` whose `T` cannot change, which makes its value when it is first
needed ([Threads](../THREADS.md#values-made-once)). A static that is shared by design
says why in its metadata, and is then not named either:

```haxe
@:processWide("interned names, which never change once added")
static final names = new Map<String, Int>();
@:threadScoped("set and cleared by each job on its own thread")
static var current:Null<Job>;
```

The reason must not be empty. The rule has no `--fix`: move each static it names
into an object the job owns, or give it a reason. The compiler's own sources are
held to it (`CompilerStaticsMain`), since a compile server runs one compile after
another in one process.

The opt-in rule `class-view` is for a package of UI descriptions: it names each
class that implements `View`, `ScopedView`, `Component` or `Stateful`. A
description is a struct, whose equality the compiler synthesizes from its fields'
types (`Child`, `Shared`, `Handler`, `Builder`), where a class compares by identity
and builds its body again whenever its caller runs.

```text
src/Badge.hx:3: class "Badge" implements View: a description is a struct, whose equality is synthesized from the types of its fields
```

A package enables it in its `[lint]` (`enable = ["class-view"]`). It has no
`--fix`, since making a class a struct changes how its fields compare.

Two more opt-in rules read the bindings of each function body, resolved as the
compiler scopes them (a sibling block, loop, catch, lambda or case pattern may
declare a name again), and run only when `--only` names them:

```bash
haxeon lint --only prefer-final src
haxeon lint --only shadowed-local src
```

```text
src/Main.hx:4: local "total" is never reassigned; declare it final
src/Main.hx:9: local "item" shadows the parameter declared on line 2
```

`prefer-final` names each `var` statement whose locals all have an initializer and
are never written, and `--fix` writes its keyword `final`. A write is what the
compiler rejects for a `final` local: an assignment, a compound assignment such as
`+=`, `++` or `--`, in the body or in a lambda or local function that captures the
local. Writing a field or an element of the local (`point.x = 1`, `list[0] = 1`)
does not rebind it, so it does not count. `var a = 1, b = 2;` has one keyword, so it
is named only when both qualify; a `var x;` without an initializer never is. A local
whose name appears in code a `#if` leaves out may be written there, so it is not
named.

`shadowed-local` names each local, loop, catch, comprehension or pattern variable,
lambda parameter or local function declared where another local or parameter of
the function with its name is visible, which it then hides. The alternatives of one
case (`case A(x) | B(x):`) bind one name and are not named against each other, nor
is a name starting with `_`. `--fix` renames the inner one: `item` becomes `innerItem`, or `innerItem2` and so on
where the file already writes that name. Its uses in interpolated strings (`'$item'`,
`'${item + 1}'`) follow; fields, keys and double-quoted strings do not, and `f(item:)`
becomes `f(item: innerItem)`. A local is reported and left when its uses cannot all be
told from the syntax: a bare case pattern (`case item:`), which may name a constant of
the matched type, a local such a pattern hides, and one that code a `#if` leaves out
mentions.

Both read the code with no defines, so the code a `#if` leaves out is not checked,
and a file that does not parse is skipped.

The rule `unbound-local` needs
types, so it is opt-in and runs only when `--only unbound-local` names it:

```bash
haxeon lint --only unbound-local src
```

It names each local whose type nothing fixes, which therefore is `Dynamic`: a
`var x;` never assigned, a `var x = null` never given a value, or a `var list = []`
never used in a way that fixes its element type.

```text
src/Main.hx:4: local "x" is Dynamic: nothing fixes the type of local "x"
src/Main.hx:5: local "list" is Dynamic: nothing fixes the element type of this empty array
```

Haxe accepts such a local and gives it the type `Dynamic` without a warning, and so
does Haxeon's compiler; the rule is there to audit code for them. A local that a
later assignment, a `push` or a typed use (a return, a typed argument) fixes is not
named. Each file is typed as the editor types it: its project is the nearest
`haxeon.toml`, `haxeon.json` or `.hxml` above it (`--manifest` is not used), and the file's module
is the entry. If a file's program has type errors, they go to standard error, the
bodies that typed are still checked, and a body that failed is not. The command exits
with 1 when it names a local or a program does not type. The rule has no `--fix`:
give each local it names a type. It runs in a program that links the compiler, like the
language server: the compiler's own (its `lint` role) when it is current, as in a release, else a tool of its own
(`cli.LintMain`) built on first use.

The opt-in rule `module-namespace` names each module-level variable or function
reached through its module's name, a Haxeon extension stock Haxe rejects (see
[Language support](../LANGUAGE_SUPPORT.md)):

```bash
haxeon lint --only module-namespace src
```

```text
src/Main.hx:8: "Settings.hits" names app.Settings.hits through its module's name, which Haxe rejects: import app.Settings.hits or write it in full
```

Haxe's forms are an import of the member (`import app.Settings.hits;`) or its full
path; a class's own static named through the imported class (`Store.count`) is
Haxe's too and is not named. It reads each file's project as `unbound-local` does,
exits with 1 when it names a use or a program does not compile, and has no `--fix`.

The opt-in rule `throw-non-exception` names each `throw` whose value's static type
is not `Exception` or a subclass of it: a `String`, an enum, `Dynamic`, or a
type variable nothing has fixed when the `throw` is typed:

```bash
haxeon lint --only throw-non-exception src
```

```text
src/Main.hx:12: throw of String, not an Exception: throw an Exception
```

Haxe accepts any thrown value, and so does Haxeon; a `catch (e:Exception)`
sees such a value wrapped in a `ValueException`. Code that throws only
exceptions never needs that wrap, and this rule checks that it does. Only the
`throw`s written in source are named, not those the compiler generates, and only
in code the project's configuration compiles: a branch of `#if` it does not take
is not typed, so not checked. It reads each file's project as `unbound-local`
does, skips a body that does not type, exits with 1 when it names a `throw` or a
program does not type, and has no `--fix`. Haxeon's own sources keep to the
subset: the compiler and its tools throw `CompileError` for a located compile
error and `compiler.core.InternalError` for any other failure.

The rule `unreachable` names each function of the files given that its program
never runs: no call, closure, dispatch to a class the program constructs, or
reflection by name reaches it from the project's roots — in an executable
project (`entry` set), its entry point(s), live host hooks (`start`, `tick`,
`liveRebuild`, ...), `@:keep`, `@:expose`, `@:native`, `@:test`, and `__init__`;
in a library project (no `entry`), every `public` API declaration (public module
functions, public classes/structs/abstracts/enums and their public methods,
constructors, property accessors, operators/conversions, static initializers,
and public interface contracts) in addition to those metadata roots:

```bash
haxeon lint --only unreachable src
haxeon lint --only unreachable --workspace demo.workspace.toml
```

```text
src/Tools.hx:14: function app.Tools.unused is never run from the entry (Main)
lib/src/Helper.hx:9: function mylib.Helper.deadPrivate is never run from any public API
```

In a workspace or multi-project build, library packages are judged against their
own `public` API roots rather than downstream executable entries, so unused
`public` library methods are never flagged while genuinely dead `private` and
`internal` helpers in libraries and dead code in executables are still caught. A
function is named only when no analyzed project reaches it, so code run by a
tests project is not named. A generic function counts as run when one of its
specializations is, and a method when an override of it is. Interface and enum
methods and extern/native functions are not named. It exits with 1 when it names
a function or a program does not type, and has no `--fix`.

### Module boundaries

`haxeon lint` checks the [`[[boundaries]]`](../MANIFEST.md#module-boundaries) of the nearest `haxeon.toml` of the files it lints
(rule `boundaries`), once per project, whichever of its files are named. It types the program of the boundaries' roots for the
manifest's `target`, without generating code, and reports each denied module they reach with a shortest chain of imports:

```text
haxeon.toml: boundary "core" reaches game.net.Socket:
    game.core.World -> game.core.Sync -> game.net.Socket
```

Only the first five are written out per boundary. It also reports an `allow` entry that matches nothing denied, so that the
list only shrinks, a `package.*` root that matches no module, and a program that does not type, whose imports it cannot vouch
for. It runs beside the other rules unless `--only` leaves it out or `--exclude boundaries` names it, has no `--fix`, and is not
part of a rule group or `[lint]`. `haxeon lint --only boundaries`, with no file, checks the project of the current directory.

`haxeon lint --workspace FILE` lints a whole workspace in one pass: every `.hx` file below the workspace file's directory, each
with the rules of its nearest `haxeon.toml`, which include those of the workspace's `[defaults.lint]`. Imports resolve as if every
`haxeon*.toml` of the workspace were given with `--manifest`. `--only`, `--all`, `--exclude` and `--fix` work as they do for
files, and PATHs narrow the pass to the files they name or hold. A file no manifest encloses gets the `default` rules.

```bash
haxeon lint --workspace demo.workspace.toml
haxeon lint --workspace demo.workspace.toml --only no-dynamic,no-untyped kit/src
```

The workspace's `[lint]` section leaves files out:

```toml
[lint]
exclude = ["third_party", "tools/legacy"]
excludeFiles = ["kit/src/kit/Imported.hx", "*.gen.hx", "schemas/**"]
```

`exclude` names directories: by name wherever they are, or with a `/` by path from the workspace file. `excludeFiles` names
source files: by path from the workspace file, or without a `/` by file name wherever they are, where `*` stands for any part of
one name and `**` for any number of directories. Directories named `build`, `out`, `vendor` or `third_party`, hidden ones and the
workspace's `buildDir` are always left out.

`[lint.excludeFilesByRule]` leaves files out of one rule only, or of a group's rules, such as a file whose hash is recorded and
which one rule would have changed. The other rules still read them:

```toml
[lint.excludeFilesByRule]
shadowed-local = ["kit/src/kit/Registration.hx"]
mutex-defer-release = ["*.gen.hx", "schemas/**"]
```

Each entry is written as those of `excludeFiles`, which still leaves its files out of every rule. A name that is no rule or group
is an error, as are `layering`, `split-packages`, `manifest-policy`, `unused-dependencies` and `undeclared-dependencies`, which check manifests and packages:
`[lint.allow]` lists their exceptions (`[lint.allowUnusedDependencies]` for `unused-dependencies`, `[lint.allowUndeclaredDependencies]` for `undeclared-dependencies`). `haxeon fmt` formats these files.

A typed rule that checks whole projects (`unbound-local`, `module-namespace`, `throw-non-exception`,
`no-typedef-mutation`, `discarded-result`, `unclosed-disposable`, `undisposed-field`, `mutex-defer-release`, `shared-mutable-static`,
`unreachable`) types the projects the workspace lists, each with all it depends on. Enabled by a manifest, by `--all` or by a group,
it reports on the files that enable it, and checks those no listed project reaches with their nearest `haxeon.toml`, as
`haxeon lint FILE` does. Named by `--only`, it instead checks every file of the projects and of what they depend on, and no other,
less the same files and those `[lint.excludeFilesByRule]` lists for it.

With `--workspace` these rules, and `missing-import` without `--fix`, share what they type: projects with compatible
settings are typed together, and a compile server of the workspace's own keeps the typed programs from one rule to the next and
from one run to the next, so the standard library and shared packages are not typed again for each project or rule. Of
`unreachable`, which types programs of its own, it keeps what it found until a file they were read from changes. The server lints
while the command reads the files for the other rules. It reads changed files again and ends when idle, as the one of
`haxeon check` does (`HAXEON_COMPILER_IDLE_SECONDS`). `--no-server`, a continuous integration job (`CI`) and
`HAXEON_COMPILER_SERVER=0` lint in a process for each rule instead, with the same findings.

`--only` takes rules of every kind together, and the command exits with 1 when any of them reports something:

```bash
haxeon lint --workspace demo.workspace.toml --only layering,shadowed-local,no-typedef-mutation
```

Rules that read files run first, then `layering`, `split-packages`, `manifest-policy`, `unused-dependencies` and `undeclared-dependencies`, then the typed rules that
check whole projects. `--fix` fixes what the rules that read files can, and the others report on the result; it is an error when
no named rule reads files. The five rules that check manifests and packages need `--workspace` and take no PATHs, so neither
does a command that names one.

The opt-in rule `layering` checks a workspace rather than files: it takes no file
arguments, reads syntax and manifests only, and has no `--fix`.

```bash
haxeon lint --only layering --workspace materia.workspace.toml
haxeon lint --only layering --workspace materia.workspace.toml --layering policy.toml
```

Its units are the manifests the workspace's projects reach through path
dependencies. The policy is the `[layering]` section of the workspace file, or of the file
`--layering` names (TOML or legacy JSON):

```toml
[layering]
layers = [
  ["projectkit", "kinematicskit", "scenekit"],
  ["collisionkit", "simkit"],
  ["robotkit-*"],
]
applicationOnly = ["robotkit"]

[layering.forbid]
app = ["bimkit", "framingkit", "humankit*", "robotkit*"]
"core/*" = ["aec/*", "manufacturing/*", "robotics/*", "sim/*", "machines/**"]

[layering.forbid-transitive]
app-core = ["haxeon-editor"]
"core/*" = ["aec/**"]
```

`[layering.forbid]` applies to both libraries and applications, mapping a declaring unit pattern (package name, trailing
`*`, or workspace-relative path glob) to forbidden target patterns. `[layering.forbid-transitive]` uses the same schema
and checks the full transitive dependency closure of every matching unit (libraries and applications), reporting the
shortest dependency chain (`via a -> b -> target`). Unlike `layers`, a pattern in `[layering.forbid]` or
`[layering.forbid-transitive]` that matches no currently reachable unit is not an error, so teams can preemptively forbid
dependencies before they are added. Both tables may be used with or without `layers`.

Layers come lowest first and name units by package name; a trailing `*` matches any
suffix. An entry with a `/` names units by the directory of their manifest, relative to the
workspace file, so a package added there needs no entry of its own: `"aec/"` is every unit
in `aec` or below it, `"core/*"` those directly in `core`, and `"core/**"` those anywhere below it.
An entry that ends in `.toml` names the manifest file. A package name, with a trailing `*` or
not, wins over any path, and of the paths that match a unit the most specific wins
(`"core/base"` over `"core/*"` over `"core/**"`), whatever the order of the layers. A unit no
layer names is unconstrained. An entry that matches no unit, or a unit that two layers match
equally, is an error in the policy. Each source file belongs to
one unit (a library before a program, then the longest source root). A reference
is an import, a `using`, or a full name in code such as `pkg.sub.Type` (lower-case
words up to the first capitalized one, not after a dot); it resolves as the compiler
resolves an import, to the longest prefix that is a module, against the unit's own
source roots, then those of its path dependencies, however deep. Only libraries (manifests without an
`entry`) are checked, as a test or an application reaches what its subject does and
more. The rule reports

- a library's declared dependency, or reference, that reaches a higher layer than its own;
- a reference to a unit the library does not declare as a dependency, which the
  compiler accepts: every source root of a project's dependency graph is visible to
  all of its sources;
- an `@:allow` or `@:access` in a library naming a module or package of a unit
  outside the library's dependency closure (a bare name is in the file's own package);
- a package (a directory holding sources, relative to a source root) whose sources
  belong to more than one library, once, naming each;
- a library that declares a dependency on a unit `applicationOnly` names.

```text
mid/haxeon.toml:6: mid (layer 2) depends on high (layer 3), a higher layer
low/src/low/Low.hx:4: @:allow(high.High) in low names high, which low does not depend on
```

Conditional compilation keeps every branch, so an import under any `#if` counts. The
command exits with 1 when it reports anything.

The opt-in rule `unused-dependencies` checks that every declared path dependency of each workspace unit is referenced
by at least one `.hx` file owned by that unit (via `import`, `using`, qualified name, `rootPackage` prefix, or
`@:access`/`@:allow`). Units with no `.hx` files and dependencies with no `.hx` files (such as pure native/FFI or
umbrella packages) are skipped. Specific dependencies can be exempted in a package's own `haxeon.toml` via
`[lint] allowUnusedDependencies = ["dep"]` or in the workspace file via `[lint.allowUnusedDependencies]`:

```toml
[lint.allowUnusedDependencies]
app = ["native-gl"]
"core/*" = ["helper-dep"]
```

```sh
haxeon lint --only unused-dependencies --workspace demo.workspace.toml
```

The opt-in rule `undeclared-dependencies` is the dual of `unused-dependencies`: for each non-excluded workspace unit, it
checks that every `import`, `using`, or qualified type reference resolving to a module in another workspace unit is
declared directly in `[dependencies]` rather than reached only transitively. Specific targets can be exempted in a
package's own `haxeon.toml` via `[lint] allowUndeclaredDependencies = ["dep"]` or in the workspace file via
`[lint.allowUndeclaredDependencies]` (both accept package names, trailing `*` patterns, or workspace-relative path globs):

```toml
[lint.allowUndeclaredDependencies]
app-core = ["haxeon-editor"]
"*-tests" = ["*"]
```

```sh
haxeon lint --only undeclared-dependencies --workspace demo.workspace.toml
```

The opt-in rules `split-packages` (also part of `layering`) and `manifest-policy` check a workspace by the
policies of its `[lint.deny]` table. Each policy has a list of exceptions under the same key in the optional `[lint.allow]`: package
names, or manifests and directories relative to the workspace file.

| `[lint.deny]` | Rule | Reports | Older keys in `[lint]` |
|---|---|---|---|
| `split-packages = true` | `split-packages`, `layering` | A Haxe package with sources in more than one library. `true` when left out. An exception is a library, or the Haxe package. | `allowSplitPackages` (Haxe packages only; also in `[layering]`) |
| `null-safety-downgrade = true` | `manifest-policy` | `nullSafety` set to `"off"`, or to `"strict"` where the workspace's default is `"strict-threaded"`. | `forbidNullSafetyDowngrade`, `allowNullSafetyDowngrade` |
| `warnings-as-errors-opt-out = true` | `manifest-policy` | `warningsAsErrors = false`. | `forbidWarningsAsErrorsOptOut`, `allowWarningsAsErrorsOptOut` |
| `unscoped-source-roots = true` | `manifest-policy` | `scopeSourceRoots = false`. | `forbidScopeSourceRootsFalse`, `allowScopeSourceRootsFalse` |
| `lint-disable = ["no-untyped"]` | `manifest-policy` | A manifest whose `[lint]` `disable` lists one of these rules, or a group that holds one. | |
| `missing-root-package = true` | `manifest-policy` | A library (`[package]` and no `entry`) without a `rootPackage`. | `requireRootPackage`, `allowMissingRootPackage` |
| `cross-package-source-roots = true` | `manifest-policy` | A `sourceRoots` entry outside the manifest's own directory. | `forbidCrossPackageSourceRoots`, `allowCrossPackageSourceRoots` |
| `overlapping-source-roots = true` | `manifest-policy` | Two library manifests whose resolved `sourceRoots` are identical or nested (ancestor/descendant). | |
| `redundant-package-dirs = true` | `manifest-policy` | A scoped `sourceRoot` of a library with `rootPackage` containing a `<rootPackage>` directory of `.hx` files. | |
| `kebab-case-package-names = true` | `manifest-policy` | A manifest whose `[package] name` is not kebab-case (`[a-z][a-z0-9-]*`, ending in `[a-z0-9]`, with no dots, underscores, or consecutive hyphens). | |
| `redundant-defaults = true` | `manifest-policy` | `version = 1`, `sourceRoots = ["src"]` or the default `outputDir`; `nullSafety`, `warningsAsErrors`, `target`, `closureParameters` or `[lint]` `preset`, `enable` or `disable` set to the value inherited from `[defaults]` anyway; a `[format]` like the inherited one. | `forbidRedundantDefaults`, `allowRedundantDefaults` |

An older key is read when neither table names its policy; a policy set both ways is an error, as is an unknown key in either table.

```sh
haxeon lint --only manifest-policy --workspace demo.workspace.toml
```

```sh
haxeon lint --manifest haxeon.toml src/Main.hx
haxeon lint --fix --manifest haxeon.toml src/Main.hx
```
