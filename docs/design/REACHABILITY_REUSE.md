# Keeping reachability walks across edits

Status: step 1 done; steps 2 and 3 proposed. What each walk follows is in [REACHABILITY_WALK.md](REACHABILITY_WALK.md),
[DEMAND_TYPING.md](DEMAND_TYPING.md) and [PROGRAM_UNITS.md](PROGRAM_UNITS.md). This note is about how a session keeps their results.

## The problem

A build asks "what does the program reach?" five times. An edit that moves one call makes most of them walk the whole program again.

| walk | reads | why it is there | new private method | private parameter |
|---|---|---|---|---|
| `DemandedBodies` | syntax | which library bodies to type | 124 ms | 130 ms |
| `ProgramUnits` | units | which units to lower | 93 ms | 98 ms |
| `IrTypeAwareWalk` | IR before the passes | which functions the passes see | 173 ms | kept |
| `IrWholeProgramNullFold`'s prune | IR after inlining | what inlining and folding left unused (release) | kept | 75 ms |
| `HlPlainBuild.reachable` | final IR | what the module holds | kept | 58 ms |

Times are on the compiler's own sources before step 1. All walks together, with the prune at the entry, were 412 of 1,044 ms for the new
method and 364 of 1,369 ms for the parameter.

## One rule, not one result

The five cannot share a result. Each reads the program in a form that does not exist yet when the one before it runs, and each finds less
than the last: typing and lowering must not wait for IR, and inlining removes calls. The last is not redundant either: in a
release build of the compiler it still drops 44 of 16,190 functions, whose last callers later passes removed.

What they can share is the rule for keeping a result:

1. **What an edit adds extends the last result.** Every walk is a least fixpoint of edges that only add, so following the
   added edges from what was reached gives what a walk of the new program gives.
2. **What an edit takes away matters only if something was reached through it.** Each walk notes, for everything it reaches, its
   *reason*: the edge that reached it first. A reason was itself reached before, so reasons lead back to the roots without a cycle.
   While every reason stands, everything reached is still reached, whatever other edges went.
3. **When a reason is gone, walk afresh**, as today.

Rule 3 is deliberate. Deleting what lost its reason and looking for another one is possible, but it is a second algorithm beside the
walk, for the case where an edit removes the first call of something. That case then costs what it costs now.

## Steps

**1. The walks before lowering (done).** Both already extended their last result, but any changed declaration made them start afresh.
Now only a change that can take something away does (`PrintsUpdate.beyondFunctions`): a declaration gone, or a field, an initializer,
a type, an enum or a library's own declaration changed. The walk sees everything a changed function names, so adding a function or
changing a signature extends. The front end takes about half as long for such an edit, and the edit 0.1 to 0.2 s less.

**2. `IrReachability`'s walk,** which the null fold's prune and the plain build both run, so one change serves both.

- The reason is a column of one function key per reached function, live class and mentioned type: some tens of kilobytes per walk.
- `IrWalkMemo` already knows which summaries changed. It gives the walk the old and the new summary of each, and the walk returns the
  extended result, or null when a reason is gone.
- A method reached by dispatch has two reasons, the call site and the class that has instances. Both are noted.
- A changed class row extends when it only gained methods or fields. A changed base, interface or field type walks afresh.
- The trim of natives, globals and classes follows from the functions reached, so it stays a pass over changed functions only.

**3. `IrTypeAwareWalk`,** with the same protocol. It has more kinds of reached things (created types, dispatch sites, typed operations,
natives), each with its reason. It comes second because step 2 proves the protocol on the simpler walk.

Steps 2 and 3 can save at most the 130 to 190 ms their walks take in the two edits above, about a tenth of each. The walks of an edit that
retypes much of the program (a parameter of `InternalError`'s constructor: 555 of 3,988 ms) gain less, since more reasons go.

## What keeps it right

- `--check-reuse` walks again after every extension and compares the sets, as it does for a held result.
- Results are sets. Nothing may read their order, which an extension does not keep.
- `WarmEditCatalogueMain` applies each kind of edit and undoes it, so it covers both the extension and the lost reason.
- A walk that extends must not be slower than one afresh: past an eighth of its functions changed, it walks afresh.

## When to stop

If step 2 saves under 50 ms on the private parameter, step 3 is not worth its code: keep step 2 only if it is small, and spend the
effort on what typing and the assembly do for an edit, which is more of the time.
