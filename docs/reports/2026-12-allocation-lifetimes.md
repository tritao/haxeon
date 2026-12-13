# Allocation sites and lifetimes

**Try separating allocations by lifetime before experimenting with evacuation.**
Two callers of the same allocation function in the request simulation have
very different survival rates. In the compiler, earlier marks also distinguish
some durable sites from transient ones. The evidence supports a controlled
experiment. No placement policy or GC threshold changed.

## What we measured

One Linux x86-64 JIT run per case on CPU 3, using the
[diagnostic build](../../benchmarks/gc/README.md#allocation-lifetimes)
from HashLink a3633bd3. We reused the bytecode and inputs from the
[page utilization study](2026-12-page-utilization.md), including the compiler
built from 0832b1a3b. The simulations and trees exclude the shutdown mark.
The compiler calls Sys.exit and retains every mark in the report. All
workload outputs matched the ordinary VM and the self-build emitted
byte-identical compiler bytecode.

| Workload | Marks | Fixed blocks allocated | First survivors | Second survivors | Mean slack MiB |
|---|---:|---:|---:|---:|---:|
| Compiler self-build | 9 | 57,912,258 | 6,037,476 | 4,444,433 | 329.73 |
| Requests | 6 | 16,777,103 | 428,055 | 266 | 25.54 |
| Frames | 64 | 17,826,060 | 1,310,986 | 1,032,458 | 6.73 |
| Mixed | 6 | 16,777,104 | 6,305,821 | 266 | 0.84 |
| Binarytrees 18 | 24 | 67,108,815 | 1,916,661 | 524,308 | 0.95 |
| Merkletrees 16 | 8 | 13,421,777 | 148,021 | 131,082 | 0.76 |

Counts cover fixed-size allocations through the last included collection.
Only first survivors with another observation can reach their second mark.
The diagnostic VM bypasses thread-local allocation buffers. The earlier
425 MiB compiler figure included all page classes with buffers enabled.
Subtracting the two figures would give a misleading estimate of savings.

## Which sites share pages

In requests, Workloads.chain called at line 36 allocated 15,790,080 temporary
cells. Only 34,397 reached a mark (0.22%). The same function called at
line 45 allocated 986,755 result cells, of which 393,392 reached a mark
(39.9%). Those results accounted for 25.02 MiB of mean slack. None survived
a second collection. Looking only for objects that survive twice would miss
this source of sparse pages.

Frames showed a longer lifetime. Every one of the 1,032,192 retained cells
eligible to reach a second collection did so. The temporary batch site
had zero second survivors. Mixed and both trees left less than 1 MiB of
mean slack each. They provide useful controls for any proposed change.

The compiler's dynamic 32- and 40-byte pages accounted for 158.02 MiB of
mean slack. Of 10,148,505 live block observations in these classes, 7,601,792
shared pages with newly dead blocks. The two largest individual charges were
at Scope.defineAs (Scope.hx line 622), called by Scope.define (7.45 MiB)
and StatementTyper.typeLocalDeclaration (6.21 MiB). These charges split
unused space across live blocks. They do not measure the cost of the
source expression or show that removing it would reclaim that space.

## Can history predict survival?

For each compiler collection, we grouped dynamic 32- and 40-byte allocations
by the site's first-mark survival in strictly earlier intervals. The site key
includes both frames, kind and size. We combined counts across earlier
intervals before dividing. These exploratory cutoffs are analysis choices.

| Earlier evidence | Later allocations | Reached first mark | Rate |
|---|---:|---:|---:|
| Fewer than 100 allocations | 18,055,435 | 2,174,318 | 12.04% |
| At most 1% survival | 11,189,869 | 60,143 | 0.54% |
| Between 1% and 25% | 1,562,052 | 46,825 | 3.00% |
| At least 25% survival | 1,477,050 | 908,189 | 61.49% |

The low-survival group accounts for 10,918,318 first-mark deaths on pages
with survivors. A useful first experiment would separate only confidently
short-lived sites, leaving new and uncertain sites on the existing path.
More than half of allocations lacked enough history. A production design
would need cheap site identifiers and a fallback for phase changes.
Capturing stacks on every allocation is only viable for diagnostics.

Compare peak RSS, page utilization, CPU time, faults and pause distributions
on the compiler and simulations, with the trees as controls. Consider
evacuation if sparse pages persist after separating predictable lifetimes.
The current measurements establish neither an RSS reduction nor a speedup.

## Compiler allocation follow-up

We first removed work where the compiler knows what it can reuse. This leaves
the managed allocator and collection policy unchanged.

* Rewriting passes can supply the previous IR function when constructing
  its replacement. The immutable argument array is reused only when the
  count, order, value IDs, names and types still match. This compares
  against the saved signature even if a pass edited the body in place.
* The SSA builder compacts its stored values and variables in existing
  scratch arrays, then appends phi bindings. It writes the resulting debug
  data directly into body columns in the original order. This removes
  temporary binding objects and the callback that recorded placed phis.
* Root scopes start numbering at zero. Sharing the prefixes for one- and
  two-digit local numbers avoids repeatedly formatting small integers.
  Larger IDs keep their original spelling. A lazy spelling experiment
  saved fewer allocations and added state to every TypedLocal.

The benchmark compiled the same frozen compiler sources from 294ae549d
with the original and modified compilers built using bootstrap/compiler.hl.
The entry was compiler.tools.HaxeonCompiler with the default HL build mode,
before rebasing onto the later jump threading and non-null changes. Both
compilers produced byte-identical HL output.

| Fixed-size allocation measurement | Before | After |
|---|---:|---:|
| Blocks allocated through the last full collection | 57,912,175 | 57,225,992 |
| Argument decoding, blocks | 364,980 | 193,107 |
| IrBuilder.bind, blocks | 129,985 | 0 |
| Fixed-size allocation volume, MiB | 2,104.83 | 2,083.49 |

These are separate diagnostic runs. The whole-process totals below use
the normal release VM's hl_gc_profile_stats at process exit, including
variable-size allocations and the final interval. Use whole-process totals
to evaluate the change since work can move between sites.

| Release VM metric, median | Before | After |
|---|---:|---:|
| Allocations | 59,184,044 | 58,520,190 |
| Allocated MiB | 3,749.18 | 3,731.02 |
| Peak RSS MiB | 937.99 | 938.06 |
| Major collections | 9 | 9 |

Three baseline runs and two final runs on Linux x86-64, CPU 3, shared load.
Cumulative allocation fell by 18.15 MiB (0.48%) and the allocation count
fell by 1.12%. Peak RSS was effectively unchanged. The small sample and
varying load do not support a compile-time speedup claim.

## SSA phi inputs

A temporary counter in the baseline compiler recorded the number of pending
phis per function and the number served by the existing pool. The self-build
used two scratch instances for 24,477 functions. Of 341,656 phi requests,
236,495 reused a pooled object. Of the 105,161 misses, 128 filled the pool
and 105,033 came from the 549 functions that needed more than 128 phis each.
The largest function needed 9,394. Increasing the pool to 256 would still
leave 63,534 requests beyond its capacity on this input.

The compiler keeps the 128-entry limit. Each pending phi now describes a
range in two reusable arrays owned by the builder, one for predecessor IDs
and one for values. A predecessor lookup can complete another phi, so the
builder appends each range only after resolving all its inputs. Pruning
unreachable edges shortens that range without shifting its neighbours.
The next function clears both arrays and reuses their storage.

We compared the compiler at ae7645d80 with this change on the same frozen
294ae549d sources as above. The separate lifetime runs recorded 525,805
fixed-size allocations in IrBuilderScratch.acquirePhi before and 105,161
after (17.65 to 4.01 MiB). Each miss now allocates only the pending phi.
The cost of growing the shared arrays is included in whole-process totals.

| Release VM metric, median of three runs each | Before | After |
|---|---:|---:|
| Allocations | 58,649,345 | 58,229,784 |
| Allocated MiB | 3,740.62 | 3,728.49 |
| Peak RSS MiB | 937.09 | 934.11 |
| Major collections | 9 | 9 |
| Elapsed seconds | 27.70 | 26.91 |

The release runs alternated which compiler ran first in each pair on CPU 3.
All outputs matched byte for byte, including the counter and lifetime runs.
The median reduction was 419,561 allocations and 12.14 MiB allocated.
The machine was shared and elapsed times ranged from 26.73 to 33.24 seconds.
Treat timing and peak RSS differences as inconclusive.

## Skipping input storage for trivial SSA joins

A temporary counter in the compiler at c6530d0b1 classified pending phis
by when their inputs became equal. The input was the frozen 294ae549d
compiler source tree used above.

| Reason for creating a phi | Created | Trivial on completion | Trivial by the end, including early cases |
|---|---:|---:|---:|
| Distinct values at a join | 164,729 | 0 | 115,756 |
| Cycle during lookup | 43,088 | 40,897 | 42,969 |
| Block still open | 133,839 | 115,679 | 122,161 |
| Total | 341,656 | 156,576 | 280,886 |

Loops and open blocks can expose a value before all its inputs are known.
We keep that value and its ID. Once the inputs are available, we check them
in the lookup scratch space. This skips saving edges for 45.8% of pending
phis. Iterator analysis still checks the replacement value for aliases.
Another 124,310 phis simplify later as replacements propagate and
unreachable edges disappear.

Reusable arrays indexed by phi ID replace the bounded pool of pending
objects. Each simplification pass keeps only the surviving IDs for the
next pass. Placement preserves creation order within each block.

| Release VM metric, median of three runs each | c6530d0b1 | After |
|---|---:|---:|
| Allocations | 58,187,436 | 58,079,244 |
| Allocated MiB | 3,726.02 | 3,722.21 |
| Peak RSS MiB | 934.66 | 933.14 |
| Major collections | 9 | 9 |
| Elapsed seconds | 36.93 | 38.52 |

We alternated which compiler ran first in each pair on CPU 3. All six
outputs and the counter run matched byte for byte. The median fell by
108,192 allocations and 3.81 MiB allocated. The previous pool already
reused some objects, so the number of skipped input lists differs from
the net allocation saving. Median elapsed time increased by 1.59 seconds.
Runs ranged from 26.55 to 43.07 seconds under shared load. Timing and
peak RSS need validation on an idle machine.

## Should SSA simplification track dependencies?

**Keep the shrinking list of surviving joins.** We traced the simplification
loop at 833c4c1dd on the same frozen compiler sources. After pruning,
11,846 functions had 185,080 joins to check. The first pass simplified
87,664. The next four simplified 31,960, 4,294, 381 and 11. The sixth
checked only 174 joins and found no changes.

A join with two distinct inputs other than itself stays live until at
least one of those values changes. We tried two ways to use that fact.

* The dependency prototype registered the join against both resolved
  inputs. A replacement marked dependent joins for another check. Each
  pass still walked the surviving IDs in order, skipping clean joins.
* The simpler prototype tracked the highest ID among such inputs seen
  so far in a pass. If every replacement had a higher ID at the time
  it happened, no previously checked join needed another pass.

| Strategy | Join checks | Input reads |
|---|---:|---:|
| Shrinking list | 327,756 | 691,906 |
| Two dependencies per live join | 228,678 | 490,030 |
| Highest input ID | 298,118 | 631,845 |

Replaying the trace showed that dependency tracking saved 99,078 checks
but initialized 739,426 lookup slots and recorded 161,470 links. The
table counts checks that inspect a join, excluding visits to clean IDs.

We timed the three strategies inside the same compiler on CPU 3. For each
function we ran 40 repetitions per strategy in table order, then 40 in
reverse order. We summed wall times across functions and divided by 80.
These estimates include restoring the active IDs and clearing their
replacements before each repetition. The machine was shared and the two
compiler invocations overlapped briefly.

| Simplification time per self-build | Run 1 | Run 2 |
|---|---:|---:|
| Shrinking list | 6.69 ms | 6.21 ms |
| Two dependencies per live join | 11.30 ms | 10.53 ms |
| Highest input ID | 6.66 ms | 6.19 ms |

Every batch matched the original resolved IDs. Both timed builds, the
trace build and a separate dependency-only build emitted byte-identical
compiler bytecode. Tracking dependencies cost about 69% more time in
this loop. The simpler check saved at most 0.03 ms in these measurements,
too little to justify extra state. Neither prototype was retained.

## Reusing syntax storage during typing

We profiled the compiler at 696331e0a and the change below on the frozen
294ae549d sources. Each diagnostic run covered nine collections. Fixed-size
blocks that never reached their first mark fell from 50,867,679 to
49,890,672 (1,825.82 to 1,782.26 MiB). This includes explicit frees.
The largest remaining frames by this measure, grouped across callers
and size classes with `scripts/gc-lifetime-report.py --by-frame --sort
unmarked_bytes`, were as follows.

| Allocation frame | Before, MiB | After, MiB |
|---|---:|---:|
| TypedBodyBuilder.decodeExpr, line 1704 | 39.28 | 39.20 |
| Generated integer array push | 37.28 | 37.28 |
| Generated bytes array push | 23.85 | 23.85 |
| DeclarationTypeTable.argumentTypes, line 597 | 17.58 | 17.58 |
| QualifiedName.parent, line 7 | 14.76 | 14.76 |

The builder's own allocations spread across its field initializers.
Of 32,384 fresh builders allocated by AstBody.encode, 31,376 came from
AstExprRef.ofSyntax. Each standalone expression used a temporary
statement and array to pass through the block encoder. The typer now
encodes the expression directly and saves its ID. Each BodyTyper owns
one syntax builder for expressions and generated statements. Finishing
the body copies column data and transfers its reference tables before
recursive typing can reuse the scratch storage. The round-trip test
holds every synthetic expression body across subsequent encodes and
decodes it directly from the saved ID.

| Release VM metric, median of three runs each | Before | After |
|---|---:|---:|
| Allocations | 58,079,562 | 57,123,425 |
| Allocated MiB | 3,721.63 | 3,671.81 |
| Peak RSS MiB | 933.14 | 933.14 |
| Major collections | 9 | 9 |
| Elapsed seconds | 27.55 | 28.29 |

The release runs alternated which compiler ran first in each pair on
CPU 3. All six builds and both diagnostic builds emitted identical
bytecode. The reduction was 956,137 allocations and 49.81 MiB using
unrounded medians. Elapsed times ranged from 26.77 to 31.27 seconds
on a shared machine. We saw no clear speed or peak memory benefit.

## Local reads during typed expression decoding

We measured against 48e6f184f on the same frozen 294ae549d sources.
Intervening optimizer changes affected generated bytecode, so we built
a fresh reference with this baseline. All six release runs on CPU 3
and both lifetime runs on CPU 4 matched that reference byte for byte.

The builder already interns locals by identity. While decoding a body,
it now creates the immutable TLocal variant once per referenced slot.
The builder clears these entries with its local table. The enclosing
TypedExpression still belongs to each use, which can have its own
flow type, span, borrowing status and semantic reference. For a known
function reference, local alias analysis reads the target name directly
from the builder's string table.

| Fixed-size blocks through nine collections | Before | After |
|---|---:|---:|
| Local read variants | 502,428 | 105,616 |
| TypedBodyBuilder.decodeExpr objects | 1,090,456 | 1,090,456 |
| All sites | 55,819,190 | 55,422,839 |

| Release VM metric, median of three runs each | Before | After |
|---|---:|---:|
| Allocations | 57,119,882 | 56,721,228 |
| Allocated MiB | 3,674.23 | 3,667.06 |
| Peak RSS MiB | 932.58 | 935.49 |
| Major collections | 9 | 9 |
| Elapsed seconds | 26.49 | 26.98 |

The median fell by 398,654 allocations and 7.17 MiB allocated. Peak RSS
rose by 2.91 MiB and elapsed time by 0.49 seconds. The release runs
shared the machine with other work and ran in order AABABB, with A the
baseline. These measurements establish an allocation reduction only.

A separate prototype routed resolved locals directly to the object
form of variable typing. It saved about 30,000 allocations in a trial
build and introduced another decision about name resolution. We kept
the existing variable dispatcher.

## Array growth in name resolution and loop analysis

We grouped the shared integer and bytes array push helpers by caller in
the previous diagnostic profile at cdaccecd5. The bytes helper includes
arrays of strings. The table counts fixed-size allocations attributed
to these helpers that did not reach their first mark. Each profile
covered nine marks on CPU 4 with the same frozen 294ae549d input.

| Short-lived allocation volume | Before | After |
|---|---:|---:|
| Integer array push, MiB | 37.12 | 29.20 |
| Bytes array push, MiB | 23.81 | 21.59 |
| Combined, MiB | 60.93 | 50.79 |

Three callers had enough information to avoid repeated growth.

* BodyResolution.declarationAt sizes the position index to the number
  of recorded references, fills it in recording order and truncates it
  before sorting. Place writes and path sets are excluded as before.
* IrLoopForest sizes its block ownership table once. Visiting outer
  headers first lets the traversal read a header's parent before claiming
  its blocks. Marking each block when it enters the worklist removes
  the separate visited array and the list of blocks awaiting assignment.
  One worklist handles all back edges and loops in the function.
* Scope.loopLocals uses a comprehension to collect exactly one source
  name per visible binding. The compiler already preallocates this form.
  Finding private maps takes a separate pass over the same bindings.

The largest remaining caller, BodyResolution.recordReference, appends
to four columns while walking the syntax. Their combined short-lived
growth was about 12.5 MiB. The number of references is unknown before
the walk. Using the expression count as a capacity estimate would
require measuring how much unused storage it retains.

| Release VM metric, median of three runs each | Before | After |
|---|---:|---:|
| Allocations | 56,730,628 | 56,579,075 |
| Allocated MiB | 3,668.88 | 3,655.84 |
| Peak RSS MiB | 934.19 | 932.47 |
| Major collections | 9 | 9 |
| Elapsed seconds | 26.91 | 27.13 |

The release runs alternated which compiler ran first in each pair on
CPU 3. All six builds and both diagnostic profiles produced identical
bytecode. The median fell by 151,553 allocations and 13.04 MiB across
the whole process. The two push helpers accounted for 10.14 MiB less
short-lived allocation in the separate diagnostic profiles. Elapsed
times overlapped on the shared machine, with no demonstrated speedup.

## Reusing name resolution buffers

A counter in aef395edc recorded 418,492 references across 15,732
columnar body walks on the frozen 294ae549d sources. The expression
count exceeded the reference count in 13,147 walks and fell short in
160. Sizing all four columns by expression count would have left
270,813 unused rows across the oversized allocations.

Each typing session now owns reusable arrays for reference codes,
names, declarations and positions. The binding walk can repeat when
an inline function must become a closure. Only the successful final
walk copies its columns into the result. This keeps cached bodies
independent of subsequent walks on the same worker. The scratch
arrays are cleared after each attempt and retain capacity for reuse.

The largest walk had 3,155 references. With the measured VM's growth
rule and 64-bit pointers, a worker reaching that size retains an
estimated 70 KiB of scratch element storage across the four arrays.
The diagnostic VM on CPU 4 recorded 163,128 fixed-size growth
allocations at recordReference before and 451 after (12.59 MiB to
33.65 KiB). Peak live fixed-size storage observed at the nine marks
rose from 152.27 to 152.40 MiB. This measure excludes large and
variable-size pages.

| Release VM metric, median of three runs each | Before | After |
|---|---:|---:|
| Allocations | 56,607,223 | 56,513,353 |
| Allocated MiB | 3,657.37 | 3,643.99 |
| Peak RSS MiB | 935.27 | 935.09 |
| Major collections | 9 | 9 |
| Elapsed seconds | 28.17 | 26.92 |

Release builds alternated which compiler ran first in each pair on
CPU 3. The whole-process median fell by 93,870 allocations and
13.39 MiB using unrounded measurements, including the final copies.
All six builds, the counter run and both diagnostic builds emitted
byte-identical output. The shared machine limits conclusions about
timing and peak RSS.

## Reusing declaration storage

We compared the compiler at 88a8d4498 with this change on the frozen
294ae549d sources before rebasing onto later main changes. The counter
recorded 99,406 declarations across 15,732 columnar body walks. Only
2,792 walks stored explicit types outside the function's parameters.
Just 67 needed initializer trees, which can occur when a local inline
call expands inside a columnar walk.

Each worker now reuses the declaration identity, name, kind, lambda
depth and initializer ID arrays. The final walk copies those five arrays
into the result. The visible binding stack and try depths stay with the
worker. Each resolution allocates its own optional syntax arrays on the
first stored type or initializer and leaves out trailing nulls. A
function's parameter types still come from the copy being typed.

| Diagnostic metric through nine collections | Before | After |
|---|---:|---:|
| Fixed-size allocations in declaration push helpers | 88,077 | 1,755 |
| MiB allocated by those helpers | 6.40 | 0.18 |
| Peak live fixed-size MiB observed at a mark | 152.40 | 151.96 |

The diagnostic runs on CPU 4 count push helpers called by the two
declaration recording methods. The whole-process measurements below
also include resizing optional arrays and copying the finished columns.

| Release VM metric, median of three runs each | Before | After |
|---|---:|---:|
| Allocations | 56,505,697 | 56,277,427 |
| Allocated MiB | 3,644.23 | 3,633.92 |
| Peak RSS MiB | 936.03 | 931.45 |
| Major collections | 9 | 9 |
| Elapsed seconds | 27.16 | 26.80 |

The three pairs alternated which compiler ran first on CPU 3. All six
release builds and both diagnostic builds emitted identical bytecode.
The whole-process median fell by 228,270 allocations and 10.31 MiB
allocated. Elapsed times overlapped and one baseline RSS reading was
about 58 MiB above the other two. Treat timing and RSS as inconclusive.

## Recursive graphs at their call sites

Run a release compile with `--ir-census`. Each function's `IR_CENSUS` row
includes a `graphs` array. The compiler records the builder, result value
number, natural loop depth and scope for each direct call to a recognized
builder outside the builder itself. This filter reads compiler diagnostics
from standard input and selects functions with graph sites.

```sh
sed -n 's/^IR_CENSUS //p' | jq -c 'select(.graphs | length > 0) | {name, graphs}'
```

`IrGraphLifetime` looks for functions returning newly allocated objects
that link the results of direct recursive calls into fresh objects. It
rejects builders that publish a child or store an external reference.
At each caller it follows references read from fields and checks direct
callees by parameter, including recursive calls. Writing a scalar field
is allowed. Returning a child, publishing a reference or passing it to
an unknown function reports the first blocking use. Unsupported uses
also block classification. The extension below follows phi inputs.

`single block` means the caller finishes using the graph in the block
containing the call. A callee may visit many blocks. `multiple blocks`
means that a caller use crosses a block boundary. Neither classification
permits freeing storage. A runtime implementation would still need to
preserve GC visibility during construction and traversal, handle unwind
paths and respect object layout and finalization.

For the size-0 cross-language inputs, both HashLink and C lowering
identified three recursive graph sites in each tree program. The stretch
tree stays in one
The long-lived tree spans blocks. The repeated tree
stays in one block at loop depth two.

| Program | Nodes built in the loop | All nodes | Loop share |
|---|---:|---:|---:|
| binarytrees | 66,759,344 | 68,332,206 | 97.7% |
| merkletrees | 14,592,688 | 14,985,902 | 97.4% |

These are source-derived counts. Each full tree of depth `d` has
`2^(d+1) - 1` nodes. Multiply by each depth's iteration count, then add
the stretch and long-lived trees for the total. The census does not
estimate dynamic call counts or change allocation.

A release compiler self-build (1,258 source files) and the other four
size-0 cross-language programs produced no matching sites. This narrow
pattern alone gives little evidence for adding managed regions to the
runtime. Across all six programs, enabling the census left HashLink
bytecode and the generated release C and headers byte-identical.

## Iterative builders and temporary collections

The `graphs` entries now have a `kind` of `recursive`, `chain` or `array`.
The census includes local allocations and direct calls returning a
recognized collection. A chain starts with a null head and links the old
head into each freshly allocated node. An array may grow by pushes or
indexed writes. To qualify as a builder, every return must give the same
fresh collection and no other use may expose it.

The analysis follows references through loop phis, field and element
reads, and the casts used for reference arrays. It also checks the
original references to freshly inserted elements, so publishing an
element before insertion blocks a local classification. Unknown calls,
unproven reference stores and other unsupported uses give a reason for
stopping. These reasons do not establish that an escape actually occurs.

In `benchmarks/gc/Workloads.hx` the loop builds a batch chain, reads it
and can save it into a cache slot in mixed mode. The census reports the
field store even though the other modes skip it. The persistent chain
crosses blocks. A mode-specific lifetime would require a separate proof.

### Release builds of the compiler and CLI

These counts use the sources at `9c61a71f2` plus this diagnostic, with
`--ir-census`. Count each array entry in each function's `graphs`
once. Both builds produced identical bytecode with the flag on and off.
The final column counts single-block sites with positive loop depth.

| Entry point | Array sites | Via builder calls | Single block | Multiple blocks | Single block in a loop |
|---|---:|---:|---:|---:|---:|
| compiler.tools.HaxeonCompiler | 13,977 | 131 | 142 | 528 | 41 |
| tools.HaxeonCli | 2,404 | 31 | 13 | 57 | 2 |

The CLI's two loop sites pass results from `PackageCompatibility.parseVersion`
directly to a comparison. Neither build had a matching chain or recursive
graph. Counts include an allocation in a builder and its callers as
separate sites. They cannot be summed as runtime allocations. Measure
execution frequency and bytes at these sites before changing storage.

### Dynamic array traffic at the single-block sites

At `074cf0a0b`, a release HashLink compiler compiled its own 1,259-source
input twice. Both outputs matched the uninstrumented bytecode byte for
byte. The same compiler built the cross-language LRU source as `App.hx`
for both Wasm targets. The release CLI installed one local path dependency
requiring Haxeon `>=0.3.0 <0.4.0`.

Temporary VM counters recorded successful `hl_alloc_array` calls and
`hl_array_reserve` growth separately. Initial bytes include the array
header, storage type word and initial capacity. Growth bytes count the
whole replacement backing store. These are cumulative requests before
allocator rounding. They measure neither retained memory nor elapsed time.

A temporary lowering log mapped IR values to calls by function, callee
and occurrence in emission order. We used the final bytecode call order
because offsets change during lowering. JIT return addresses identified
the allocation and its caller, including results of direct builders.
All 41 compiler and two CLI single-block loop sites mapped. Five compiler
and two CLI sites outside loops lacked a matching call and are excluded.
The loop columns count initial allocations only.

| Workload | Loop allocations | Loop bytes | All initial array bytes | All growth bytes |
|---|---:|---:|---:|---:|
| Compiler self-build | 7,379 | 413,224 | 952,987,390 | 740,334,557 |
| Compiler self-build, repeat | 7,449 | 417,144 | 956,415,988 | 742,295,841 |
| LRU to wasm32 | 51 | 2,856 | 21,866,646 | 24,687,399 |
| LRU to wasm-gc | 54 | 3,024 | 18,642,853 | 24,281,672 |
| CLI install | 4 | 224 | 230,352 | 5,941 |

Only `GenericInstantiation.specialize` and `IrClassTypeTests.transform`
hit the loop candidates in the self-builds. The first run recorded 4,390
and 2,989 allocations respectively. The CLI made two calls at each of
the two version comparison sites. Even eliminating all initial allocation
at the mapped single-block sites, including those outside loops, would
cover less than 0.23% of initial array bytes in either self-build.

The larger opportunity spans many callers. Across `HashMap` specializations,
`rebuild` requested 115,356,616 and 115,397,456 bytes for new tables.
Backing stores grown by `set` requested another 162,526,917 and 162,611,144
bytes. Together these accounted for about 16.4% of all array traffic in
both builds. A third stack frame on the repeat traced the largest single
table growth call site to `AliasTable.set` (4,514,016 bytes).

Test capacity hints for maps populated from known-size inputs before
pursuing managed arenas for these loop sites. Measure small and sparse
maps too. Reserving for every input can waste space when keys repeat or
only a fraction of the input is inserted.

### Reserving HashMap tables

`HashMap.reserveTable(expected)` sizes the bucket and hash array for an
expected total number of distinct keys. The key and value arrays grow
as entries arrive. This keeps generic storage free of placeholder values
and limits the cost of overestimating. Up to four entries still use the
small representation. A reservation preserves the positions of removed
entries, so tombstones can still cause an earlier rebuild.

The compiler supplies a hint for distinct integer or string literal keys
and for unfiltered comprehensions keeping the original range index or map
key. It skips loops with jumps, arrays of unknown distinctness, computed
keys and identity maps. The source expression is evaluated once.

The following release HashLink runs compare `6b65eda9b` with that revision
plus the change. Each row gives medians of nine processes per version,
alternating the order on CPU 3. Allocation comes from `hl_gc_profile_stats`
at exit and peak RSS and time from GNU time. The machine was shared and
the clock resolution was 10 ms. All output checksums matched.

| Integer map workload | Allocated bytes before / after | Peak KiB before / after | Seconds before / after |
|---|---:|---:|---:|
| Dense | 134,823,880 / 107,164,472 | 79,560 / 72,176 | 0.17 / 0.12 |
| Small | 86,401,144 / 86,401,144 | 74,712 / 74,720 | 0.11 / 0.11 |
| Sparse | 61,729,120 / 61,729,120 | 67,916 / 68,100 | 0.09 / 0.09 |
| Duplicate | 9,877,608 / 9,877,608 | 17,252 / 17,304 | 0.03 / 0.03 |

Each repetition `r` built `[for (i in 0...8192) i => i + r]` and added
the value of key 1 to a checksum. Dense and duplicate ran 240 repetitions,
with duplicate using `i % 3` as key. Sparse kept only `i < 3` and ran 1,500
times. Small used four entries and ran 400,000 times.

Two compiler builds per version on the same 1,259-source input showed
no clear end-to-end gain. Elapsed time ranged from 13.97 to 14.87 seconds
before and 14.45 to 14.47 after. Both allocated about 3.77 GB and peaked
near 975 MiB RSS. The candidate reproduced its own bytecode in both runs.
The 20.5% allocation reduction applies to the dense construction test.

### Reserving the key and value arrays

`values.reserve(n)` hints at a total capacity while keeping every element
and the current length. HashLink and native AOT use the runtime's existing
growth rules for ordinary arrays and inline value lanes, including arrays
seen through a dynamic view. This requires no default element. Wasm and
the IR interpreter currently ignore array capacity hints.

`HashMap.reserve(n)` reserves the table and asks the key and value arrays
for space. The compiler calls it under the same distinct-key conditions
as the earlier table hint. Callers that only want the table can still use
`reserveTable`. Maps grown by individual calls to `set` without any hint
retain the old growth policy.

The same workloads and protocol as above compared `fd040a5df` with that
revision plus array reservation. Both binaries ran on the same VM with
the new native available. All checksums matched.

| Integer map workload | Allocated bytes before / after | Peak KiB before / after | Seconds before / after |
|---|---:|---:|---:|
| Dense | 107,164,472 / 59,029,768 | 72,152 / 66,332 | 0.15 / 0.15 |
| Small | 86,401,144 / 86,401,144 | 74,724 / 74,728 | 0.14 / 0.13 |
| Sparse | 61,729,120 / 61,729,120 | 67,940 / 68,060 | 0.12 / 0.10 |
| Duplicate | 9,877,608 / 9,877,608 | 17,236 / 17,232 | 0.05 / 0.04 |

The dense test allocated 44.9% fewer bytes and peak RSS fell 8.1%.
The other tests allocated identical byte counts. Machine load exceeded
20 on 16 CPUs during the run, so the timings cannot establish a speedup.

Both self-builds reproduced the compiler bytecode. On the same 1,259
sources the baseline took 16.44 and 21.68 seconds and the candidate took
21.62 and 28.39 seconds in an alternating order (baseline first and last).
Each allocated about 3.77 GB and peaked between 992,020 and 997,668 KiB.
This workload showed no meaningful memory gain. Recheck the slower
candidate times on an idle runner before attributing them to the change.

### Incremental insertion and replacement

Compared three policies with `a7d2af565` using release HashLink on CPU 3.
We kept the existing growth thresholds.

- Reserving both arrays for the new table at each doubling reduced bytes
  by 21.8% at 8,192 entries but increased them by 22.5% at 129 entries.
  Many maps stop before the extra space pays for itself.
- Raising maximum occupancy from one half to two thirds saved 36.5% at
  1,025 entries. At 9,000 entries, six million hits interleaved with six
  million misses went from 90 to 190 ms median user CPU over five runs.
- Compacting a full table when one quarter of entries were dead saved
  40% of allocated bytes for 8,192 entries with 32 rounds replacing a
  quarter each. Median user CPU rose from 80 to 130 ms over five runs.

Instead, the map now rebuilds the bucket prefix while moving surviving
entries forward. It reads each old hash once, overwrites only positions
already visited, and leaves unused hash slots past the logical end alone.
Growing the table still preserves positions for active walks.

The insertion check built maps of consecutive integer keys using `set`,
repeating each size for roughly 1.2 million total insertions. Allocated
bytes and counts matched exactly at all 22 sizes from 4 to 8,192. The
replacement check filled a map of size N, then removed the oldest D keys
and added D new keys each round. Each process repeated the 32-round test
`floor(1500000 / (N + 32 * D))` times. Checksums matched. These are median
process CPU milliseconds over ten runs per version, alternating order.

| N | D | Before | One-pass compaction |
|---:|---:|---:|---:|
| 64 | 33 | 76.36 | 70.14 |
| 64 | 48 | 63.81 | 60.11 |
| 64 | 64 | 57.41 | 55.34 |
| 8,192 | 4,097 | 93.07 | 90.61 |
| 8,192 | 6,144 | 80.91 | 78.91 |
| 8,192 | 8,192 | 71.47 | 70.51 |

All trial compilers emitted identical bytecode for the same 1,259-source
input. One build with one-pass compaction took 19.00 s versus 14.53 and
16.14 s for baseline builds on the shared machine. All three allocated
about 3.78 GB. These samples do not establish an end-to-end speedup.

### Temporary arrays in call typing and enum lowering

Generic calls now record borrowing one argument at a time. Built-in calls
use the receiver offset directly and check the primary signature before
building overload diagnostics. The typer allocates a pending list only for
callbacks and compacts it in place between inference passes. It revisits
skipped defaults starting at the first gap. Lowering a nullary enum
constructor emits an empty operand range directly.

Two release compilers built the same 1,259 sources frozen at `023ae37b8`
on HashLink. A local probe read `hl_gc_profile_stats` at process exit.
The run order was candidate, baseline, baseline, candidate.

| Compiler | Mean allocations | Mean bytes allocated | Collections per run |
|---|---:|---:|---:|
| Baseline | 58,122,107 | 3,774,216,968 | 9 |
| Candidate | 57,789,519.5 | 3,765,517,528 | 9 |

The compiler made about 332,588 fewer allocations per build (0.57%).
Elapsed times ranged from 16.39 to 26.29 seconds on a shared machine.
These runs establish no timing improvement. Compiler bytecode matched
across versions. All six cross-language programs produced identical
HashLink bytecode and generated AOT C and header contents across versions.
The HashLink sample outputs passed. The AOT comparison covered code
generation only.

### Array allocation after callback inference changes

A release compiler built at `e95c0ef87` compiled the same 1,259 sources
frozen at `023ae37b8` twice. Both outputs matched the baseline bytecode.
A local HashLink probe captured three stack frames for initial array
allocation and backing storage growth. The counts include each growth
event separately. Bytes include the array header on creation and the
storage type word and full requested capacity on each allocation. These
figures measure cumulative traffic and do not estimate live memory.

| Site | Events A | Events B | Bytes A | Bytes B |
|---|---:|---:|---:|---:|
| All array sites | 12,845,893 | 12,846,057 | 1,687,154,445 | 1,692,799,062 |
| HashMap.set growth | 645,852 | 646,074 | 162,666,582 | 162,619,310 |
| HashMap.growTable creation | 105,446 | 105,483 | 115,379,888 | 115,334,712 |
| HashMap.set creation | 1,088,270 | 1,088,410 | 68,258,300 | 68,266,088 |
| NonNullBodyFlow via IrPassScratch.filledInts | 7,004 | 7,100 | 51,742,352 | 52,439,368 |
| IrPositionTable.intern | 2,904 | 2,904 | 31,427,088 | 31,427,088 |
| IrFieldStores.new | 417,248 | 417,248 | 26,286,624 | 26,286,624 |

The three HashMap rows cover multiple specializations and callers,
including pushes attributed to the calling method. Together they account
for about 20.5% of requested array bytes. For a smaller, focused experiment,
measure which lists in each function's field summary remain empty when
analysis ends. Check both fresh and deserialized summaries before changing
their representation. The constructor counts alone cannot show how many
lists could be omitted.

### Lazily populated field summaries

A diagnostic build counted the 16 lists in each function's field
summary on the same frozen input. Of 417,232 lists in 26,077 newly
analyzed summaries, 375,579 were empty (90.0%). The shared empty
summary accounts for the other 16 arrays in the earlier constructor
profile. An unchanged restart returned the stored output directly.
After a comment edit forced a rebuild, 228,531 of the 270,048 lists in
the 16,878 decoded summaries were empty (84.6%). The instrumented
restart subsequently failed during HashLink lowering on an unresolved
generated hash equality function. Those counts describe the decoded
summaries only.

A missing list now represents zero entries. Readers use read-only empty
views and the first append allocates storage owned by the summary. The
query store still encodes zero counts for absent lists. Direct and virtual
call argument lists start with a count only when a call contributes an
argument.

Release builds used the same frozen 1,259 sources and exit counters as
above. The order was candidate, baseline, baseline, candidate. All four
outputs matched byte for byte.

| Compiler | Mean allocations | Mean bytes allocated | Mean peak RSS (KiB) | Collections per run |
|---|---:|---:|---:|---:|
| Baseline at `0c124c28d` | 57,775,558 | 3,763,406,916 | 992,066 | 9 |
| Lazy lists | 57,033,127 | 3,746,440,808 | 998,300 | 9 |

The compiler averaged 742,431 fewer allocations (1.29%) and 16,966,108
fewer allocated bytes (0.45%). Mean peak RSS rose by 6,234 KiB. These
shared-machine runs establish no elapsed-time or peak memory benefit.

Both release compilers reused unchanged whole-build results from their
own stores. After appending a comment to the frozen compiler entry file,
each failed on its own store at the same missing generated hash equality
function in `HashMap<Int, Bool>.addTable`. A smaller project with a changed method body retyped one function
on restart, emitted the same bytecode as a fresh build and returned 42.
The field-summary codec test also checks that decoding leaves absent
lists unallocated and that appending to a decoded list leaves the original
summary unchanged.

### Follow-up on generated helpers after a restart

The entry module held the primitive hash helper. A comment edit caused
the loader to skip that module while restoring the helper's callers.
The loader now marks missing shared helpers through the same dependency
index as missing generic functions. On a restart that skips typing
entirely, restored helpers still contribute the structure layouts they
recorded.

Repeating the comment edit on the frozen 1,259 sources restored 855 of
1,260 module records, retyped 114 functions and re-encoded zero of 790
sections. The output matched both the initial build and the frozen
baseline byte for byte.
