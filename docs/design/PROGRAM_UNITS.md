# Program units: one mark decides what a warm build keeps (design note)

Status: implemented. Helpers, specializations, structures, and library-body reachability are unified in `ProgramUnits` (steps 1 to 4); `sweepUnreachedBodies` is deleted.

## Problem

A warm build keeps what earlier builds typed: functions, specializations, helpers, and the structures their units met. Whether the
program still has each one is answered in four places, by four rules:

- **Shared helpers** stay while a function that stays uses them (`ModuleFunctionEdges.stillCalled`, over helper edges). Their
  `origin` names their subject, not a requester ([HELPER_OWNERSHIP.md](HELPER_OWNERSHIP.md)).
- **Specializations of generic functions** stay while a unit asks for one (`reachedSpecializations`, over the askers' records).
- **Library bodies** stay while the walk or typed code reaches them (`sweepUnreachedBodies`, a mark over units). It runs only after an
  edit that can drop a reach.
- **Structures** stay with the units that met them, which typing estimates before the prune decides (`ModuleStructures.stays`).
  `programObjects` then corrects that estimate for the units the prune removed.

A warm build is wrong exactly where two of these disagree about one unit. Two such bugs were fixed on 2026-12-07: structures of
removed specializations stayed, and a helper asked for by another helper was dropped. Each rule is a partial model of the same
question: *would a fresh build of these sources type this unit?*

## Decision

**Liveness is one mark over units.** The program's units are those reached from its roots along the units' recorded edges. Every
consumer reads that one set: the prune, the helper and specialization rules, and the structure list. The four rules above are
deleted.

**Staleness stays per module.** Whether a kept copy is the current one is a separate, local question, and `pruneModule` keeps it:
- a helper typed again in another module supersedes the old copy;
- a body typed again supersedes the lambdas of its earlier typing;
- an invalidated unit goes;
- the members of a specialized owner the program no longer has go with it.

A unit the mark reaches can still be stale; a stale unit is never kept for being reached.

### The mark

Units are functions, field initializers (`Class.__init.x`), struct constructors, specialized owners and generated helpers, as the
sweep's mark has them (`unreachedBodies`).

**Roots:**
- what the walk reaches;
- the functions the build's modules hold that are not generated, and field initializers;
- the current specialized owners and their members;
- the units the program's set-up asks for outside every unit (`DeclarationReads.programUnits`).

A function its module does not hold is no root, though its record stays: a body typed only for its errors, or not reached.

**Edges.** A marked unit marks:
- what its record read of `Unit` facts: the specializations and helpers its typing asked for, including those asked for while
  boxing to `Dynamic`;
- what was made for it: its lambdas, its dispatch entry, and the per-use helpers made for it (an iteration or function adapter);
- its physical owner.

Asking for a shared helper records a read of it (`TypingSession.requestHelper`), so the records hold every helper a unit's code
calls; the mark does not read IR. With the sweep (step 4) it also follows what typed code reaches (`ReachedBodies.reachesOf`, or
the kept `TypedReaches`) and, for a created class, its members, constructor, instance initializers and bases.

A shared helper's `origin` is its subject (HELPER_OWNERSHIP.md): it decides which module holds the helper, not whether it stays.

**Origin owns only what nothing else calls.** A generated function that is not shared stays and goes with its origin: a lambda,
a per-use adapter, what was made while typing that one body. That is right only while code made with the origin is all that calls
it. A function used by name across units must be a shared helper whose origin is its subject, kept by its users' `Unit` reads.
Key path literals and their accessors broke the rule: they were made once per path and named after the first unit that used it, so
an edit that typed that unit again dropped them under unchanged users. `--check-reuse` holds the rule after every prune
(`FrontendPrunePhase.checkOriginCalls`): a kept function's call to a non-shared generated function from outside its origin chain
fails the build.

### Cost

`stillCalled` and `reachedSpecializations` run on every build today and walk every module's edges and every asker. The mark
replaces them. It must cost no more on a build that cannot lose a unit, and nothing on a no-op.

**The session keeps the last mark.** A build marks afresh only when an edit can unmark something:
- the sweep's triggers: a module left the program, the static extensions or the roots changed, or a changed declaration or body no
  longer gives what it gave first ([REACHABILITY_REUSE.md](REACHABILITY_REUSE.md), 2b to 2d);
- a unit's record lost a `Unit` read;
- a unit was removed, or invalidated and not made again (a field's initializer or an inline constant that only moved is made again);
- a specialized owner left the program;
- a function of the last mark typed again no longer made something it made before;
- a module left the build;
- a unit the program's set-up asked for is no longer asked for and is no root by itself. A build that keeps a field's inferred
  type asks for its initializer no more, and the initializer is a root all the same.
- a module returned with a library function the last mark does not have, and the build does not know what the program reaches: a
  call compiled to a primitive (`Std.int` of a floor) records no use, so the extension cannot find it from its caller.

Otherwise the last mark stands, with what the build typed, the records it wrote and the specialized owners it gained marked from:
adding edges cannot unmark anything. A unit whose record the build wrote with a `Unit` read it did not have is followed though the
last mark has it. `--check-reuse` marks afresh on every build and compares. The mark is a value of the session
state, replaced by each build that prunes, so a build that is not taken leaves the last one.

## Steps

1. Built: the mark is the single liveness for helpers and specializations. `pruneModule`, `keepsPrune` and `applyPrune` read it in
   place of `stillCalled` and `reachedSpecializations`, and the facts' list of askers is gone. Marking afresh on every build cost
   15% of a no-op, so step 2 came with it.
2. Built: the session keeps the mark, and a build marks afresh only on the triggers above; the no-op and body edit cost what they
   did.
3. Built: the program's structures are those the units the prune kept met (`publishKeptStructures`, after the prune, from the
   modules' lists), beside those this build's typing met. `ModuleStructures.stays` and `programObjects`' correction are gone, and
   typing no longer lists kept units' structures.
4. Built: the sweep's mark (`ReachedBodies.reachesOf` / `TypedReaches`, created classes' constructors, methods, instance
   initializers, and bases, and `wholeReach`/`checkedReach`) is folded into `ProgramUnits`, `sweepUnreachedBodies` is deleted,
   and `pruneModule`, `keepsPrune`, and `applyPrune` drop unreached library bodies directly from `ProgramUnits`. (Pre-typing
   retention estimation in `FrontendTypingPhase.helpersMadeAgain` still uses `ModuleFunctionEdges.stillCalled`.)

## Checks

- **Each step:** `--check-reuse` re-marks and compares on every build, holds the origin rule above, and the warm-edit tests pass.
- **Steps 1 and 3:** the edit replay passes.
- **Steps 2 and 4:** the perf guard passes, with no new baseline.
- **Catalogue:** one new case per liveness edge, each failing when its edge is left out.
