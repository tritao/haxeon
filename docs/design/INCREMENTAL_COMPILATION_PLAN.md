# Simplifying incremental compilation

Progress · 2026-12-16

The first migration covers ordinary generic methods with closed representation types
([ADR 0042](../adr/0042-results-are-owned-by-stable-identity.md)). Stop expanding the migration
here. Keep normal invalidation for open types, key-path constants and unsupported declarations.
Revisit specialized class owners or another producer when a real edit trace shows repeated work.

Run `GenericEditMain` with 100 and 1000 callers, 200 generic declarations and six edits using
`--check-counts`. Each compatible body edit retyped zero callers in both runs. A signature
change retyped all 100 and 1000 respectively. These counts establish invalidation behavior.
Track cold allocation and application latency separately before claiming an end-to-end speedup.

## Long-session checkpoint

[GenericChurnMain](../../benchmarks/query-stages/GENERIC_EDITS.md#repeated-specialization-removal)
exercises the last root for each of two specializations. At both `9fa38abe0` and `dc223ce55`,
500 cycles matched fresh bytes on every edit. Between edits 100 and 2,000, the post-collection
counts stayed at 103 module states and 208 IR functions. Source files grew from 361 to 2,261
on both revisions. Live memory rose by about 1.2 MiB in each run.

After releasing retired declaration lookup maps, live memory grew from
9.6 to 10.6 MiB across the same interval (previously 9.7 to 10.9 MiB). All 2,000 edits
matched fresh output. The file counts were unchanged. Retired lookups scan the retained
declaration IDs in reverse to preserve the last match for duplicate keys.

Keep the memory investigation open. `Compiler.retireSources` can release text and bytes while
`SourceFileTable` still holds the file and its declaration metadata for packed spans. Any change
to that lifetime must preserve diagnostics from older results, generated views and rollback.
Test distinct edits as well as undo cycles before claiming a bound on retained memory.

The live AOT UI guard also remains open. On the pinned app at `e0c2d4173aa1`, the full
watch and growth sequence retained 279.3 MiB on the parent and 279.2 MiB on the candidate,
both above the 278.3 MiB ceiling. Preserve the preceding watch history when comparing runs.
Alternating Audio Lab builds produced identical Wasm for the same sources on both compilers.
A quiet runner is still needed for a latency verdict.

## Design

Keep the session query database. Give each generated specialization an explicit way to rebuild from
its own inputs. Make callers depend on the parts of its result they use. Apply the same rule to the
first expensive IR stage where measurements show unnecessary propagation.

The first milestone is deliberately small. After moving a generic method in source, regenerate any
needed position data and implementation **with zero unchanged callers retyped solely to request it**.
Then delete the caller-selection workaround. This is a correctness and ownership milestone. Measure
the effect on latency separately.

This continues [Compiler foundations](COMPILER_FOUNDATIONS.md), [Query engine](QUERY_ENGINE.md),
[Warm rebuild reuse](WARM_REBUILD_REUSE.md) and [Typing generic code once](GENERIC_TYPING_ONCE.md).
Preserve [ADR 0025](../adr/0025-persisted-query-database.md) on stored identities,
[ADR 0036](../adr/0036-functions-lower-as-they-are-typed.md) on lowering and
[ADR 0038](../adr/0038-a-function-body-has-one-owner.md) on body ownership.
Keep the existing compilation order where ordering is semantically significant.

## Evidence and scope

The reference is main at `3c31ad246` and two local experiments, `4373bbfae` and `d8de3a453`.
Check their landing status before starting. The experiments are evidence for the design, not prerequisites
to merge unchanged.

| Edit on the 1,000-unit live workload | Retyped after member tracking | Retyped after position handling | Regenerated after position handling |
| --- | ---: | ---: | ---: |
| Body edit | 5 | 5 | 1 |
| First unrelated field insertion | 5,003 | 13 | 1,004 |
| Same-width unrelated field rename | 6 | 6 | 1,004 |

The insertion both changes a class and moves methods. Split those events in tests. The regenerated
list includes work reported by the inliner. Its length alone cannot establish how many functions
changed machine code, how many were patched or which stage dominates latency. The loaded machine
did not establish a wall-clock win.

## Ownership rules

For every result, answer three questions separately.

1. **Is it needed?** Reachability starts from this build's roots and includes demand from reused units.
   A stored value alone cannot keep a specialization alive. Drop unrooted cycles.
2. **Is it current?** Validate the reads of the producer against current inputs. A missing input,
   unresolvable identity or incomplete read set forces recomputation or the existing conservative path.
3. **Did its observable result change?** Recompute a stale result once per key and revision, subject to
   the existing cycle rules. Replace its reads even if the answer is equal. Only advance the change
   revision for consumers that observe a different answer. A failed build publishes nothing.

`ComputedQueryKind.put` already preserves the change revision on equal values and can replace the
reads. Use that behavior for results computed by an existing stage. Keep `RecordedQueryKind` for
units whose reads the typer records. Its transitive `latestChange` answers whether an input moved,
not whether a recomputed answer differs. Introduce a computed result only at a boundary where that
distinction saves work or removes a second validity rule. Avoid a second scheduler or cache.

| Concern | Owner | Consumers and observable changes |
| --- | --- | --- |
| Lookup and signature | Declaration prints, facts and recorded reads | Typing observes selected declarations, failed lookups, inheritance, access, defaults and inferred types. Enumeration observes the complete list. |
| Specialization identity and demand | Existing specialization registry and per-unit uses | Reachability observes stable keys and references from live roots. Request order and first caller are irrelevant to identity. |
| Physical call contract | Generic representation and ABI computation | Call lowering observes receiver, argument and result representations, calling convention and any required layout. Type checking also observes the semantic signature. |
| Implementation | Specialization producer and IR stages | Inlining, constant evaluation, purity and other body-sensitive consumers read the specific body or analysis result they use. |
| Locations | Source anchors, diagnostics and debug writer | Location consumers see current spans. Location-dependent generated names and source-sensitive language features stay explicit inputs. |
| Publication | Backend and live patch writer | Encoded code, relocations, descriptors, debug information and runtime compatibility determine what must be emitted or reloaded. |

These are responsibilities. They do not each require a new query kind.

## Migration sequence

Each step should be independently reviewable and reversible. Keep an existing safe path until the
replacement passes the same tests. Record which code is deleted at each cutover.

### 0. Establish the baseline and write the decision

- Reproduce the two local experiments against the current main revision. Run the same tests on
  unmodified main. Resolve or isolate existing failures in edit replay, NativeKit, the generic method
  reference case and wire invalidation. Keep normal publication guards enabled.
- Add a small edit sequence to the existing test harness with several callers in separate modules,
  two specialization keys, one caller using both and an unrelated control. Exercise a pure line move,
  a field added after the method, a field added before it, a rename, a real body edit and a signature edit.
- Extend existing invalidation explanations in diagnostic mode. Trace one specialization from
  `GenericInstantiation.specialize` through `TypingSession.useSharedUnit`, `DeclarationFacts`,
  `SemanticAssembly`, `FrontendTypingPhase` and `FrontendIrAssemblyPhase.selectChangedFunctions`.
  Record the triggering read, producer, prior and current result, and first downstream stage to expand
  the changed set. Count requested, verified, recomputed, changed, lowered, encoded and patched functions
  separately. Reuse existing metrics where possible. Do not retain traces in normal sessions.
- Write a short proposed ADR covering the three ownership rules, equality for the first result,
  persistence, cycle handling, failure recovery and the code it replaces. Review it before changing
  behavior. Update the older design notes' status paragraphs when the implementation changes.

**Exit** — A repeatable test explains the extra caller and identifies the first source of downstream
fan-out. Instrumentation leaves output and dependency sets unchanged.

### 1. Capture a complete specialization request

Start with ordinary generic function and instance method specializations. Keep specialized class
owners, closures and generated helpers on their current paths until their own inputs are understood.

- At the existing request site, record enough data to call the current specialization builder without
  the caller's typing stack. Audit origin, owner and receiver, static or instance mode, substitutions,
  representation policies, concrete iteration arguments, constraints, key-path constants and build inputs.
  Distinguish key material from dependencies resolved against current declarations. Verify every
  required field against `GenericInstantiation.typeSpecializationBody` and its elaborated and
  argument-dependent paths.
- Preserve the existing emitted name and registry contract. A key-to-name mapping alone cannot
  reconstruct the request. Use structured identities and canonical types. Do not parse generated names
  to recover types or retain syntax trees, caller contexts or duplicate bodies.
- First compare requests in check mode. Two callers sharing an emitted key must agree on every input
  that affects generated code. Test reordered callers and workers. A conflict must produce a diagnostic
  in check mode and conservative rebuilding in normal mode. Resolve any identity collision before cutover.

**Exit** — Reconstruct both specialization paths in a test with no caller context. Compare their
outputs, diagnostics, recorded reads and generated dependencies with the existing path. No change
to naming, emission order or stored format in this step.

### 2. Separate demand from rebuilding

- Keep per-unit specialization uses as demand edges. The caller still records the semantic and
  representation facts it consumes. Preserve whole-unit reads until narrower results have proven
  equivalent for each consumer. Check-only typing must not emit unused code.
- Compute reachability from current roots and kept units. Share one traversal policy between
  `retainedFromPrevious` and `retainedFromPreviousCached` in `FrontendTypingPhase`. Keep the fast
  index and an independent full traversal as a check-mode oracle. Preserve the existing rules for
  anonymous helpers, generated types, owner members and restored demand roots.
- Schedule stale, reachable requests alongside the typer's existing demand processing. Reuse the current builder
  and shared outputs. Deduplicate work before descending into recursive calls. Preserve deterministic
  merge order independently of which caller records demand first. Reconcile newly discovered uses
  until no new reachable requests remain. Remove outgoing uses from replaced or deleted results.
- Persist the minimal request through the existing query store when a restarted build needs it.
  Remap process-local IDs, version incompatible records and reject incomplete entries. Fall back to
  ordinary typing when replay is unavailable. Test a restart with different interned IDs and a failed
  edit followed by a fix. Keep all publication inside the build transaction.

**Exit** — Deleting or reordering the first caller does not change the remaining specialization.
Removing the last root drops it and its otherwise unreachable helpers, including cycles. Restored,
warm and fresh builds agree. Rebuilding the producer no longer requires selecting a caller.

### 3. Cut propagation at the call contract and remove the workaround

- Start with a single consumer, an ordinary call to a moved generic method. Use the existing signature
  and representation results where sufficient. If the physical contract has no suitable result,
  expose its smallest complete value through the query database. Define equality over all observed
  fields. Use full comparison in check mode to validate any fast equality or fingerprint.
- Keep position-independent syntax for representation decisions. Keep line and offset reads where
  code generation, generated names, diagnostics or defaults observe them. Reuse declaration-relative
  locations already present in IR and lowering. Test line changes separately from offset-only moves.
  Keep live debug-table limitations explicit until the runtime can update them safely.
- For a body change with an equal call contract, validate callers against that result. Revisit inliners
  and all other body-dependent consumers through their own reads. Retain conservative invalidation
  for inference, layout, constants, constraints or other dependencies until explicitly covered.
- Remove `DeclarationFacts.reuseCaller`, `movedSpecialization`, the per-build caller selection map
  in `SemanticAssembly` and the test requirement that exactly one caller retype. If the local
  workaround has not landed, omit it. Keep the tests for member misses and changed method bodies,
  updating assertions to check the consumer that actually observes each change.

**Exit** — With multiple unchanged ordinary callers, a pure source move retypes zero callers solely
for demand. Each required implementation is rebuilt at most once per stable input revision. A
contract change still reaches every affected caller. An equal result with different reads follows
the new reads on the next edit, including after restart.

### 4. Reduce downstream work one measured stage at a time

- Use the trace from step 0 to choose the first stage that propagates equal results. Inspect IR
  generation, inlining, layout, lowering, linking and patch publication separately. A field insertion
  can genuinely change layout. Do not set a blanket target of 13 regenerated functions.
- Feed that stage's verified change set to the existing stage driver. Preserve identity for unchanged
  values where supported. Compare structural equality only where its cost is justified. Keep whole-program
  analyses conservative where a global invariant is required.
- Run the old and new decisions side by side in check mode. Compare final IR, encoded output, actual
  patch contents and running behavior. Remove the superseded scan or duplicate validity rule once
  equivalent. Repeat only where measurements justify another migration.

**Exit** — The selected stage does less measured work on real edits, with no unexplained output
differences or material regression in cold time, retained memory, restart cost or live latency.
If the changed outputs are required, document the reason and move to the next measured cost.

## Validation and release

| Scenario | Required evidence |
| --- | --- |
| Same result, different reads | Switch dependency A to B while the result stays equal. Editing A then has no effect, editing B does. Repeat after restoring the store. |
| Lookup and layout | Add a shadowing member, change visibility or a default, change a generic constraint, reorder value fields and change an inferred result. Compare diagnostics and affected consumers. |
| Demand and ordering | Two shared keys, nested specializations, recursion, last caller removal, changed entry point, module rename, parallel worker order and a check-only request. Compare reachable emitted symbols. |
| Failure and persistence | Failed edit, retry, stale store, renumbered identities, warm restart and a second no-op restart. No stale output, leaked request or unnecessary store rewrite. |
| Backend and live behavior | Compare warm and fresh artifacts where deterministic, normalized IR and diagnostics elsewhere. Verify live checksum, patch or reload choice and debug locations against the documented live contract. |

Use `QueryEngineMain`, `MethodCallInvalidationMain`, `GenericElaborationMain`, `GenericOwnerPolicyMain`,
`WarmRebuildReuseMain`, `StoredModulesRestartMain` and
`MultiEditRestartReplayMain` as starting points. Include `SpecializationMembersMain` on revisions with
on-demand member typing (present at `3c31ad246`). Add a focused test where none covers the invariant.
Run the existing edit replay both continuously and with `--restart`, with history that includes the
relevant compiler changes. Run live fixtures with `--check-reuse` and `--verify-ir`. Keep an independent
fresh-build comparison, since two paths sharing a faulty equality test can agree.

Compare the small fixture, the 1,000-unit workload, compiler self-builds and a real application.
Use deterministic work counts in ordinary CI. On a quiet runner record paired baseline and candidate
cold, no-op, first-edit and repeated-edit times, peak and retained memory, store size and restart time.
Report sample count, median and tail latency with sufficient samples. Agree on budgets from baseline
variance before judging speed. Include long sessions with repeated add/remove cycles. Keep or revert
each step independently based on correctness, complexity removed and measured cost.

**First deliverable** — A characterization test, a trace for one shared method and a proposed ADR.
The first production change captures request data without changing behavior. Defer broader IR work,
new cache formats and generated-name changes until the corresponding evidence warrants them.
