# Dead code warnings (design note)

What Haxeon reports about code that does nothing, where each check runs, and how a project controls it. Level 1 (`W1005`)
is implemented; the rest is planned.

## What exists

- `E1012` (unreachable statement): an error, from `ControlFlow` in `BodyTyper`. The first unreachable statement of a run is
  reported.
- `unused-imports`: a lint rule (`UnusedImports`, `haxeon lint`) with `--fix`. It is not part of a compile, so the editor never
  shows it.
- `E1020` (duplicate switch case) and `E1033` (unused must-use value): errors.
- Warnings: `DiagnosticSeverity.Warning`, `W1001`–`W1004`. `TypingWarnings` keeps typing warnings by source function across
  incremental compiles. No warning can be turned off except `W1003`, through its null-safety rule.
- `IrReachability`: the whole-program function reachability the backends prune with. Nothing reports from it.

Haxe itself reports unused variables and imports only in its display diagnostics, not when it compiles.

## The checks

There are three levels, because each answers a different question and runs at a different place.

### 1. Unused local (`W1005`): per function, at parse

A binding declared in a body and never read. This includes a named local function that is never called, a loop variable, a
pattern binding (`case Some(x)`) and a `catch` variable.

- **Where.** In the parser's per-function walk: `LocalBindingChecker` walks every body as a `BindingWalker` at parse time
  (`Parser.checkLocals`, after each body), rejects writes to finals and records the reads of each declaration, in one
  walk. `BindingWalker` resolves every use to its
  declaration (by the position of its name), so shadowing and sibling blocks are already correct.
- **Why parse time.** The result depends only on the module's own text. It is the same for every entry point and every
  demand-typing order, and it changes only when the module is parsed again. So incremental compiles need nothing new, and
  functions that are never typed are still checked.
- **What counts as a read.** A `used` hook. A write alone (`x = 1`, `x++` as a statement) is not a read. A compound
  assignment `x += 1` (and `++x`) is a write that reads `x` only to update it. It does not count as a read, as in Rust.
  The parser marks it (`Assignment(..., compound = true)`), so the walker does not infer it from the desugared form.
- **Messages.** "Unused local x" when a binding is never read or written, and "Local x is assigned but never read" when it
  is only written. Both use `W1005`.
- **Exempt.**
  - names starting with `_` (`var _ = f()`, `catch (_:E)` and `case Some(_x)` all parse today);
  - the parser's own temporaries (`TemporaryDeclaration`), and an inline local function's parameters, which the walk
    declares again at each call;
  - `scoped` locals, which are held for their cleanup;
  - parameters (see below).
- **Parameters are not reported.** At parse time, nothing tells us whether a method implements an interface, satisfies a
  callback's type, or keeps a signature that overrides elsewhere rely on. Warning there would be noisy, and the `_` rename it
  asks for would change named-argument spellings. Swift does not warn about unused parameters either. Unused parameters
  belong to level 2, where the typer knows the method's contract.
- **Conditional compilation.** The AST is what is left after `#if`, so a local used only in an inactive branch would look
  unused. The conditional pass records the byte ranges it leaves out (`ConditionalSource.inactive`), and the parser hands
  them to the check: a candidate is not reported when its name is written as a word in one of those ranges between its
  declaration and the end of its function. A comment or string that names it does not count, and only candidates pay,
  over only the left-out code of their own function.
- **Pattern alternatives.** `case A(x) | B(x)` binds `x` once per alternative. A read of any of them reads all; the warning
  is reported once, and its fix renames every alternative, which must bind the same names.
- **Fix.** Rename the binding to `_name`, as a `DiagnosticFix`. The parser cannot tell whether an initializer has effects,
  so there is no "remove the declaration" fix.
- **Plumbing.** `Parser.warnings` → `ModuleState.parseWarnings`, replaced on each parse; `TypingWarnings.publish` puts them
  first in the module's diagnostics. Only modules outside the standard library are checked, and not in a recovering
  (editor) parse, where a broken statement would hide reads. The language server sends the LSP `Unnecessary` tag for
  `W1005`, so editors fade the name.
- **Name spans from the parser.** Every binding form (`var`, `scoped var`, a local function, a loop or comprehension
  variable, a catch variable) and every declaration (type, field, method) carries the span where the parser read its
  name (`nameSpan`, optional trailing parameters and fields, so no existing match changes). `BindingWalker.declare` passes
  it to the `declared` hook, and both checkers report and fix at it; nothing searches the text for a name. A local the
  parser generated has none and gets no fix.

### 2. Unused private declaration (`W1006`): per module, at parse

Implemented. A declaration only its module can name, and that the module never names:

- a private module-level variable (`private var`; Haxeon has no private module-level function);
- a `private` type (class, interface, enum, abstract, typedef);
- a private member of a type nothing outside the module can subclass: an `abstract`, an `enum`, or a `private` class.
  A public `final class` is not one: no subclass reaches its private members, but `@:privateAccess`, `@:access` and
  `@:allow` in another module can.

Haxe's `private` also reaches subclasses, and members are private by default, so a private member of a public class is not
reported: that needs every subclass in the program.

- **Where and how.** `PrivateDeclarationChecker`, run on each parse beside `LocalBindingChecker` (`ModuleAnalyzer.parseText`),
  so the result follows the module's text alone, like `W1005`. A candidate is unused when its name is written exactly once
  in the module's source bytes: its declaration. Any other mention (code, an interpolated string, an inactive `#if`
  branch, a comment, a string such as a `Reflect.field` name) keeps it unreported, so the check can miss an unused
  declaration but never reports a used one. Resolved references were the first plan; the text decides the same question
  soundly for module-private names, without typing, and is cheap: per candidate, a byte search that allocates nothing
  and stops at the second occurrence.
- **Exempt.** Anything with metadata (`@:keep`, `@:op`, `@:from`, `@:allow`, ...; `@:noWarning` aside), overrides, externs,
  constructors, property accessors (`get_`/`set_`), the methods of a type that implements interfaces, names starting with
  `_`, and the members the compiler or runtime calls by name (`toString`, iterators, `hashCode`, `equals`, `compare`,
  `dispose`, `main`).
- **Left out.** Unused parameters of private and local functions: a local function may be passed where a signature is
  fixed, and no module-level function is private, so the sound cases are few.
- **Repo result.** None in `src/` or `packages/`; three in test inputs.
- **Known limit.** It decides by the text, not by resolved references, and keeps a hand list of implicitly called
  members. Resolved references become possible once the typer records the references of every body (with demand typing,
  unreached bodies are not typed); until then the text answer is the sound one.

### 3. Unreachable code in a program: a report, not a warning

Implemented: `haxeon lint --only unreachable FILES` (`TypedLint`, `UnreachableFunctions`). Only the whole program knows this,
and a library has no single entry, so it is a lint, not a compile diagnostic.

- **What runs.** The lint compiles each project that holds a given file, from each of its entries, without inlining, in a
  compiler session (whose program keeps what nothing reaches). `IrReachability` walks it from the entry, the `@:keep` and
  `@:expose` functions and the live host's entry points (`LiveEntryPoints`).
- **IR functions know their source.** A specialization is `IrFunctionKind.GenericSpecialization(generic)`, the canonical name
  of the generic function it copies, set from `TypedFunction.origin`; an `Ordinary` function is its own source. So the
  lint never reads a source function out of a `$generic:` name. The state codec writes the name only when it identifies a
  function, not in a code fingerprint, which leaves out where code came from. A lambda needs no origin: it runs only if
  the function that makes it does.
- **What is declared.** The module's functions as typing records them (`ModuleState.signatureFingerprints`, which name them
  as the program does), found from the syntax so each report is at its name. A function nothing names is never typed, so
  it is missing from the program and reported.
- **Overrides.** A method a reached override replaces counts as reached (the IR objects' base chains): dispatch runs the
  override, and the method is its contract.
- **Several programs.** A file can be in two projects (an app's sources that its tests project also compiles). A function
  is reported only when every compile that includes its module leaves it out.
- **Left out.** Enum methods (they become `custom-method` providers, whose subject would have to be mapped back to the
  declaration), interface methods and externs.

## Control

Implemented (step 2).

- **Rules.** `CompileOptions.warnings: Array<WarningRule>` (`--warning=NAME=LEVEL[:PATH]`). A rule names a warning
  (`unused-local`, `null-default`, ...) or `all`, a level (`off`, `warn`, `error`) and a package or module path (whole
  segments; empty for every module). The last rule that matches decides, so a later, narrower rule refines an earlier one.
- **Applied when reported, not when found.** `Compiler.warnings` (and the language service's `diagnostics`) levels each
  stored warning: off drops it, error raises its severity, and `Compiler.reportWarnings` fails the compile with the raised
  ones. A compile finds the same warnings whatever the rules say, so `CompileOptions.key` leaves them out: changing them
  compiles nothing again, and a compile server session takes each request's rules without a reset. This also lets a parse
  warning (`W1005`) obey rules without a re-parse.
- **Per project.** The manifest's `[warnings]` table (name or `all` → level; `all` applied first). The build moves each
  package's setting onto its own paths (`CompilerInputs`, the paths null safety uses). A local package (path, workspace,
  the root) uses its own setting; a fetched one (registry, git, Haxelib) gets `all=off`.
- **Per build.** `haxeon build|check -W NAME=LEVEL[:PATH]` or `-W LEVEL` (every warning). The order is: local packages'
  rules, then the command line's, then the fetched packages' silence, so `-W error` raises every warning the project can
  fix and nothing turns a fetched package's back on.
- **Per declaration.** `@:noWarning("unused-local", ...)` on a type, field or function silences the named warnings inside
  its span; with no argument, all of them; an unknown name is `E1024`. The ranges are read at parse
  (`ModuleState.warningSuppressions`).
- **Standard library.** The parser does not check it for unused locals; other warnings inside it are reported as before.

## Order

1. Done: `LocalBindingChecker`, parse-warning plumbing, `W1005`, the rename fix and the `Unnecessary` tag, with what it found
   in `src/`, `packages/`, `benchmarks/` and the test harnesses cleaned up. Test inputs (`tests/programs`, `differential`,
   `fixtures`, `formatter`, `dap`, the UI value-type cases, the error examples) keep theirs.
2. Done: `WarningRule` options, the manifest and CLI, `@:noWarning`, and `-W error`; `W1001` is silenced through them.
3. Done: `W1006` unused private declarations.
4. Done: the `unreachable` lint, with `GenericSpecialization` naming its generic function.
5. Done: code after a `try` whose every branch returns or throws is the warning `W1007` (`unreachable-code`), once per
   block, and is typed and built as Haxe builds it (`ControlFlow.alwaysReturnsOutsideTry`); any other unreachable
   statement stays `E1012`, reported at the first one.

The "never reassigned `var`" warning (FUTURE_LANGUAGE.md) uses the same walker as level 1. It is left for when `let` lands.

## Typing warnings and the query engine

`TypingWarnings` keeps the typer's warnings across builds outside the query engine (QUERY_ENGINE.md, Inventory). Each module
holds a map from the source function or initializer that raised them to its warnings (`ModuleState.typingWarnings`), and
every build reconciles it: what was typed again replaces its entry, what was reused keeps it, and an entry whose declaration
is gone is dropped. That needs the module's declarations, the interface default copies, and a rollback copy of each module
it writes. Generation warnings take a second path (`publishGeneration`). A no-op build still walks what it typed and compares
lists. That cost is kept small (only functions with warnings, or a stored entry, are recorded), but it is not zero.

In the engine, a warning is part of the result that raised it. A typed unit's recorded result carries its warnings, and a
generated function's computed result carries those its generation raised. A module's warnings are then a summary over its
units' results, the parser's first. A reused unit brings its warnings along, a deleted unit takes them with it, and a
rollback undoes them with the result. Nothing is reconciled by name, and a no-op reads no warnings at all. Parse warnings
stay where they are, since they already follow the parse.

This lands with the slice of QUERY_ENGINE.md's step 3 that puts a unit's typed body into the database beside its record
(3b, "Design changes from the plan"). The warnings belong with the body that raised them: while module state keeps the body,
the warnings stay beside it.

## Checks

- Targeted programs for each binding kind and for shadowing, sibling blocks, lambdas capturing a local, `#if`-only uses,
  compound assignment and `_` names. Compare against Haxe's display diagnostics where Haxe has the same rule.
- Self-compile byte-identical (warnings change no output) and warning-free.
- Parse time on the incremental guard: level 1 adds work to an existing walk, so the guard must not move.
