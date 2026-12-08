# 38. A function's body has one owner

Date: 2026-12-08

## Status

Proposed.

## Context

A build that keeps no session needs a function's syntax body only to type it. Once typing ends, publication lowers the
typed program and pruning reads declarations, not bodies. Yet the bodies stay alive until after publication, the window
that sets a cold build's peak. Several places hold them:

- each module's parse (`ModuleState.ast`), its lookup parse and semantic models;
- the module's canonical declarations (`canonicalAllFunctions`, `canonicalClasses`), and the same canonical functions in
  the semantic assembly (`SemanticAssemblyResult.functions`, `canonicalProgram`) and the semantic program
  (`SemanticProgram.program`).

Canonical copies share their bodies by accident of construction: `AstFunctions.withName` and its siblings copy a function
and pass its `statements` array along, so one array is reachable from three holders.

Measured 2026-12-08 on the frozen self-compile, census of pages only, all byte-identical:

| | today | bodies released when typing ends |
|---|---|---|
| live at the end of typing | 352 MB | 267 MB |
| `syntax` lifetime group live at the end of typing | 51 MB | 0.9 MB |
| peak | 1226 MB | 1191 MB |

The release was tried by emptying each canonical function's `statements` in place. It works, but it is not the design to
keep:

- **It frees by aliasing.** A body is freed everywhere only because the copies share one array. A copy that ever copies
  its statements silently stops the release from freeing anything.
- **A late read is silent.** A stage that reads a body after the release sees an empty function and compiles wrong output
  instead of failing.
- **The checking mode cannot take it.** `--check-reuse` reads bodies again after typing, so it had to skip the release,
  and the mode meant to check the path would not run it.

Pruning already stopped needing the parse (`ModuleState.canonicalConstructors`, de7104b2d); it now reads declarations
only. Typed functions hold no syntax, and lambdas keep their statements inside their enclosing body.

Considered and not chosen:

- **Emptying the arrays in place**, as above.
- **Bodies kept in a table keyed by function**, read by key instead of through the declaration. It fits the query
  engine's direction (a body as a query input), but it moves every reader to a lookup at once and decides keys that the
  query engine's own design should decide. A handle does not stand in its way: the table can later hold the handles.
- **Typing and releasing module by module.** Demand typing and generic specialization ask for bodies late, and the gain
  (at most the bodies, about 60 MB) needs collections inside typing to come back.

## Decision

1. **A body is a value of its own.** `AstFunction.statements` becomes `AstFunction.body`, an `AstBody`: a final class
   that holds the statements. A copy of a function that keeps the body passes the same `AstBody`, so sharing is by the
   body's identity, written in the type, not by an array that happens to be shared.
2. **Every body has one owner, which made it.** The parser's bodies belong to the module's parse; the canonicalizer's to
   the module's canonical declarations; a body the typer generates (helpers, conformances, accessors) to the build that
   generated it. An owner registers each body it makes and releases them all at once.
3. **A released body fails loudly.** Releasing drops the statements and marks the body; reading a released body throws
   an internal error that names the function. Nothing reads an empty function by mistake.
4. **A build that keeps no session releases bodies when typing ends**, before typing's collection, so the `syntax`
   group's pages go back for publication. The declarations stay until after publication, as today. `--check-reuse`
   takes the same release: what it reads again after typing reads it from what typing kept, or keeps those bodies by
   asking their owner explicitly.
5. **The output does not change.** The self-compile stays byte-identical at every step.

## Consequences

- The cold build's peak falls by about 35 MB (1226 to 1191 MB measured with the in-place release), and live data at the
  end of typing by about 85 MB.
- A session can later release a module's bodies once its functions are typed and lowered, and the persisted query store
  can evict and reload bodies through the same handle.
- Every reader of a function's statements changes once, from `fn.statements` to `fn.body.statements`: about 145 reads in
  43 files (typed functions' `statements` included in that count, and unchanged) and about 190 places that build
  functions.

## Steps

1. **`AstBody`.** The type, and every function built and read through it; owners register what they make. No release
   yet. Byte-identical.
2. **Audit after typing.** List what reads a body after typing in each mode (one-shot, `--check-reuse`, analysis,
   session), with released bodies failing loudly under a test option that releases them in every mode.
3. **Release when typing ends** in builds that keep no session, `--check-reuse` included. Measure: peak, live at the end
   of typing, the `syntax` group's census, allocation, main-thread instructions.
