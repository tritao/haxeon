# Keeping reachability walks across edits

Status: steps 1 to 3 done. What each walk follows is in [REACHABILITY_WALK.md](REACHABILITY_WALK.md),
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

**2. The walks over IR hold while their reasons stand (done).** Both read a function as one list of edges (`IrEdges`), each a number,
and follow each distinct edge once, noting the function that gave it first (`IrEdgeGivers`). That function is the edge's reason. When an
edit changes a function the walk read, `IrWalkMemo` compares the old list with the new one: if every new edge was already followed, and the
function still gives each edge it gave first, the result is last build's and nothing is walked. The rule is in the memo, so one
change served all five walks: the two of `IrTypeAwareWalk`, the two of the null fold's prune, and the plain build's, whose trim reads
the same edges.

Adding a call of a function already reached went from 588 to 375 ms, and undoing it from 787 to 556 ms. Two walks over the program's
types, one after inlining and one in the backend had taken about 228 ms of it.

**2b. The walks before lowering hold while their reasons stand (done).** Step 1 still started afresh when a changed body named less
than before. Both walks now keep what gave each edge first (`EdgeGivers`), made by their last walk afresh and kept in the session.
`DemandedBodies` takes an edge as a name read in its scope, a type created or a method called in a module, and a body that names less
keeps the walk when it still names each thing it named first and the walk reached nothing the record did not. The program then reaches
what the record's walk reached, which also tells `ProgramUnits` which library bodies stay roots. `ProgramUnits` takes an edge as a unit
or a created class; a unit followed again that still gives each edge it gave first keeps the mark extended instead of marking afresh.
A name that leads to no declaration, such as a local or a field read through one (`box.width`), is not recorded as given:
nothing was reached through it, so a body that stops naming it takes nothing out.
What else each walk reads is unchanged: a declaration change (until 2c and 2d), a module leaving, changed static extensions or demand roots still walk
afresh, and a unit that only typed code roots (a specialization asked for in this build) is a root of that build alone, so a record is
kept only when such roots find nothing the lasting roots did not.

Undoing the added call of step 2 went from 563 to 376 ms; the call edit of the guard from 1.020 to 0.973 G instructions.

**2c. The demand walk holds across a declaration edit (done).** A declaration gives edges as a body does, so the record names it as
their giver: a created type gives what its declaration writes (bases, field types, what initializers name, the static extensions
it brings in), a static field that is read gives its type, and a module gives what its declarations root (a `@:keep` function or
class of a library, a static initializer). A build that changed a module's declarations follows them again as they are
(`DemandedBodies.followAgain`), with the module's functions the record followed, whose unqualified names mean what the module now
declares. It keeps the result while nothing the record followed is gone, each changed giver still gives what it gave first, and the
build reached nothing the record did not; else it walks whole, as it does when a library declares a function it did not, which no
recorded edge leads to.

**2d. The program's units hold across a declaration edit (done).** What marks a created class's members is its declaration, not the
unit that creates it, so the record names the class as their giver: its instance initializers, constructor, methods and base
(`ProgramUnits.declare`). An edit the demand walk was kept through follows again the created classes of the modules it changed, and
every specialized owner, and the mark stands while each still gives what it gave first. A field's initializer is a root by its
declaration alone, which no giver records, so the mark is made afresh when a changed module no longer makes one a root or no longer
declares a unit of the mark (`lostRoot`).

Adding a field without an initializer to a class 3,000 units use spends 62 ms publishing the program where it spent 173 ms.

**2e. The program's units go on with what an edit adds (done).** An extension that adds units notes what gave each new edge first, in
a record over the last one (`EdgeGivers.base`), so the next edit still knows every reason. As in a marking afresh, a unit that only
its own build has as a root, because it typed it, is followed last, and the record goes when that finds more. A new library body is
one of those: only the demand walk tells whether it stays. The demand walk itself keeps no record of a function an edit added, so the
declaration edit after one still walks whole and marks afresh.

A field added after one with an initializer publishes in 62 ms where it took 226 ms, at 3,000 units.

**3. The walks over IR go on with what an edit adds (done).** A walk hands `IrWalkMemo` a function that goes on from where it ended
(`end`). When a program only adds to what the walk read, the memo calls it with what is new (`IrWalkGrowth`): the functions and classes
that joined, and the functions read that give new edges. The walk follows those and gives a new result; the callers see a kept one, so
`--check-reuse` compares it as it does any other.

It starts afresh when something may have lost its place:

- an edge lost the function that gave it first, or a function the walk read left;
- a native, global or enum row changed, or a class's in more than fields that still hold every type they held and methods it gained;
- a class gained a method that one it extends has, which a call through the class went to before;
- a name the walk had gone to, finding no function or class, has one now; or a provider joined.

A new closure went from 1,270 to 1,082 ms and a new method with its call from 1,289 to 1,141 ms. Taking them back still walks afresh. The
kept walks hold about 5 MB in the server.

A class that gains methods adds to what the walk found: the walk reaches them when it keeps every method of a created class, and asks
again what the code generated for the class, and for each that extends it, calls. The reachability of a plain build and the null fold
(`IrReachability`) look methods up as they go, so they still start afresh, as does the choice of inline enums.

The steps that choose representations (inline enums, closed tags, scalar arguments) still run again for a new closure, though they find
what they found. What they read of a function is a set of facts too, so the rules of steps 2 and 3 could serve them.

## What keeps it right

- `--check-reuse` walks again for every held result and compares the sets.
- Results are sets. Nothing may read their order, which an edit can change while the walk holds.
- `WarmEditCatalogueMain` applies each kind of edit and undoes it, so it covers both the extension and the lost reason.
