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
  declaration (`name@offset`), so shadowing and sibling blocks are already correct.
- **Why parse time.** The result depends only on the module's own text. It is the same for every entry point and every
  demand-typing order, and it changes only when the module is parsed again. So incremental compiles need nothing new, and
  functions that are never typed are still checked.
- **What counts as a read.** A `used` hook. A write alone (`x = 1`, `x++` as a statement) is not a read. A compound
  assignment `x += 1` is a write that reads `x` only to update it. It does not count as a read, as in Rust. The walker
  needs to tell a compound assignment's own read apart from other reads; the parser knows which form it read.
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
  unused. In a file that has `#if`, a candidate is not reported when its name is written after its declaration somewhere
  the lexer made no token (an inactive branch, or a comment or string, which only drops a warning). Only candidates pay
  for the check, and only in files with `#if`.
- **Pattern alternatives.** `case A(x) | B(x)` binds `x` once per alternative. A read of any of them reads all; the warning
  is reported once, and its fix renames every alternative, which must bind the same names.
- **Fix.** Rename the binding to `_name`, as a `DiagnosticFix`. The parser cannot tell whether an initializer has effects,
  so there is no "remove the declaration" fix.
- **Plumbing.** `Parser.warnings` → `ModuleState.parseWarnings`, replaced on each parse; `TypingWarnings.publish` puts them
  first in the module's diagnostics. Only modules outside the standard library are checked, and not in a recovering
  (editor) parse, where a broken statement would hide reads. The language server sends the LSP `Unnecessary` tag for
  `W1005`, so editors fade the name.
- **Spans are bytes.** Declaration keys and spans are byte offsets; finding the name searches the source's bytes, not
  its string, or a non-ASCII character earlier in the file shifts the result.

### 2. Unused private declaration (`W1006`): per module, after typing

A declaration that nothing can reach because nothing in its module names it:

- a private module-level function or variable;
- a `private` type;
- a private member of a class nothing can subclass: an `abstract`, an `enum`'s methods and constants, or a `final` class;
- an unused parameter of a private function or of a local function. Nothing outside can rely on these signatures.

Haxe's `private` also reaches subclasses, and Haxeon members are private by default, so a private member of an open class
is not reported. Doing so would need every subclass in the program.

- **Where.** From resolved references, not names. `SemanticIndex.indexTypedFunction` already records what each typed body
  resolves to. The check runs once a module's bodies are typed and asks, for each candidate, whether any reference resolves
  to it.
- **Exempt.** `@:keep`, `@:expose`, `@:access`/`@:allow`/`@:privateAccess` naming the type from any loaded module (a
  declaration-level fact, cheap to collect), an `override`, an interface implementation, a native binding, `main`, and the
  members that generated code calls by name (`toString`, `iterator`, `hashCode`, operator and conversion methods).
- **Reflection.** A private member of a type that a dynamic access or a `Reflect` call could name is not reported.
  Reflection is how `IrReachability` handles this too, so the two stay consistent.
- **Incremental.** The answer for a module depends only on that module's typed bodies plus the set of access grants. Store
  it like typing warnings, keyed by module, and recompute it when the module is typed again or the grants change.
- **To verify before building:** whether `SemanticIndex` is filled during a command-line compile, or only for the language
  service. If only the latter, the check records its own references while typing instead.

### 3. Unreachable code in a program: a report, not a warning

Public functions and types nothing reaches from the entry point. Only the whole program knows this, and a library has no
single entry, so it is not a compile diagnostic. It is a lint rule (`haxeon lint --only unreachable`) that runs
`IrReachability` on the project's build and lists the project's own functions it did not reach. For a library, its public
API is the set of roots.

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
3. `W1006` unused private declarations.
4. The `unreachable` lint.
5. Separately, as the roadmap already plans: `E1012` after a `try` that always returns becomes a warning. Every
   unreachable statement is then reported, not just the first.

The "never reassigned `var`" warning (FUTURE_LANGUAGE.md) uses the same walker as level 1. It is left for when `let` lands.

## Checks

- Targeted programs for each binding kind and for shadowing, sibling blocks, lambdas capturing a local, `#if`-only uses,
  compound assignment and `_` names. Compare against Haxe's display diagnostics where Haxe has the same rule.
- Self-compile byte-identical (warnings change no output) and warning-free.
- Parse time on the incremental guard: level 1 adds work to an existing walk, so the guard must not move.
