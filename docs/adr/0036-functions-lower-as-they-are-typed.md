# 36. A function is lowered to IR as soon as it is typed

Date: 2026-12-08

## Status

Accepted for steps 1 to 3, which are done. Step 4 was built, measured and not adopted (*Step 4, measured*, below): on
HashLink it raises the cold build's peak.

## Context

A build types the whole program, then publishes it: `FrontendCompilation.publishFunctions` walks the typed functions, files
each into its module's state and lowers it to IR (`IrGenerator.generateFunction`). IR generation waits for the end of
typing because it reads facts derived from the finished typed program (`ProgramFacts.of`) and the objects made from its
classes (`IrProgramAssembler.objectsFrom`).

So at the end of typing the typed body of every function is alive at once, and that is where a cold build's memory peaks. A
heap census at each collection of the frozen self-compile (`HL_GC_CENSUS_AT=0`, after ADR 0034 and the allocation cuts of
2026-12-08) shows:

| collection | when | live |
|---|---|---|
| 1 | after semantic analysis | 297 MB |
| 2 | at the end of typing, before publication | 351 MB |
| 3 | after publication | 208 MB |
| 4 | in the IR passes | 233 MB |
| 5 | in HashLink lowering | 221 MB |

Resident memory peaks at collection 2. Of its live data, typed trees hold about 70 MB by nearest owner (expression kinds 34,
expressions 28, statements 9), with their arrays and strings on top; by collection 3 they are gone. A collection runs after
every gigabyte allocated, so peak is about the data live at a collection plus that gigabyte: the typed trees of the whole
program are the largest part of the peak that no later phase needs. A session already lets go of package code's typed bodies
once lowered (`releaseTypedBodies`), but only after publication, so its cold build peaks at the same point.

Lowering is also where the compiler can later use more than one core. Parsing already runs on threads (`--parse-threads`),
and the query engine plans to evaluate independent queries on several threads because its keys and values are immutable and
its reads explicit (`QUERY_ENGINE.md`). Moving lowering next to typing must keep that open: a design where lowering reads
tables typing is still writing would tie lowering to typing's single thread for good.

### What lowering reads, and when it exists

Audited 2026-12-08 (step 1).

- **`ProgramFacts`**, by number of reads in `ir/gen`: `valueClasses` 17, `classBases` 6, `genericOwnerAlias` 3,
  `observableStateOwner`, `nativeAbiTarget`, `genericClasses`, `enumConstructorCounts` 2 each, `typedInterfaceContracts`,
  `observableFieldBits`, `equatableTypes`, `enumVoidPayloads`, `enumPayloadTypes`, `enumEquatableTypes` 1 each. All derive
  from the program's enums, classes and interfaces.
- **Objects** (`IrGenerator.withObjects`): field layouts for field access (`IrLocalsBuilder.fieldGet`) and flat records,
  made from the typed classes after typing, plus the closure objects typing makes.
- **Generator scratch**: `IrGenerator` holds working storage it reuses from one function to the next (`builderScratch`,
  `scratch`), so one generator lowers one function at a time.

Most of the enums, classes and interfaces come from declarations and exist before any body is typed. These are made while
bodies are typed and, today, completed only after every body (`ProgramTyper.drainRuntimeTypes`):

- generic owner specializations (a class per specialized owner, typed when the drain reaches its request);
- enum representations;
- key-path helpers and their cache classes;
- functions closure conversion generates;
- then the generated helpers (hash, compare, equality, enum text, copy, codecs, adapters, flags, raw and enum methods,
  dynamic structures) and reflection's requests, to a fixed point.

So a body typed early can name a specialized owner whose class, facts and object do not exist until after the last body.

What reads all typed functions after typing reads their signatures, not their bodies: typing warnings
(`TypingWarnings.publish`), inferred signatures (`publishInferredSignatures`), structures by origin (`publishStructures`)
and the `--check-reuse` closure-object check. The semantic index reads bodies, and keeps them, when the build indexes.

## Decision

1. **Lowering a function is a pure step.** Its inputs are the typed function with its lambdas, the program's declaration
   facts and the record of each type it names; its output is the function's IR. It writes nothing another lowering reads,
   and the working storage it uses belongs to the lowering, not to a generator shared across functions. Functions can then
   be lowered in any order, and later on several threads, without changing anything they produce.
2. **Facts are made once per type and never changed.** The facts of the declared types are made before bodies are typed.
   A type typing makes (a generic owner specialization, an enum representation, a key-path cache class, a closure
   environment) gets its record, facts and object layout together, when it is requested, not when the drain types its
   methods; the record goes into a table where each type is written once, as interning does, so any reader sees it whole
   or not at all. A read of a type with no record is an internal error: an ordering mistake fails loudly instead of
   lowering against a partial table. Method bodies of a specialization are still typed later, as functions of their own.
3. **A function is lowered when it and its lambdas are typed, then its body is released.** The typed function keeps its
   signature, warnings and what later steps read; its statements go. What a session keeps stays as it is: helpers, and
   bodies the semantic index needs.
4. **The output never depends on the order functions are lowered in.** The program lists its functions, and everything
   written follows, in the order it does now. Identities lowering interns (`IrSymbol`, type ids) must not decide the order
   of anything written; a test option lowers in reverse order and the output must be byte-identical to the normal order.
5. **The output does not change.** The byte-identical self-compile is the oracle for every step.

Running typing or lowering on several threads is not part of this decision: it needs its own measurement and ADR. This one
makes lowering ready for it and takes the memory now.

## Consequences

- Expected: the typed trees of the whole program are never live at once. Measured: true, but the peak rises; see
  *Step 4, measured*.
- Lowering becomes a step that can run per function, in any order, on any thread; a later parallel lowering changes where
  functions are lowered, not what lowering is.
- `ProgramFacts` stops being derived from the finished program: it is the declared types' facts plus a write-once table
  that grows by whole records. `--check-reuse` compares the finished facts as now.
- A generic owner specialization's shape (alias, base, value class, interfaces, fields) is made at request time. If a field
  type needs more typing than its declaration and type arguments give, that typing moves to the request too.
- Publication stops being a phase of its own for functions: its per-function part moves next to typing; its whole-program
  parts (unit reads, structures, digests, inferred signatures, warnings) stay after typing and read signatures only.

## Steps

1. Audit what lowering reads and what typing makes during bodies. Done: *What lowering reads, and when it exists* above.
2. Records at request time: a specialization's, an enum representation's and a key-path cache class's facts and object
   layout made when requested, into a write-once table, with the missing-record error. Byte-identical.
3. Lowering as a pure step: working storage per lowering instead of per generator, and the reverse-order test option.
   Byte-identical in both orders.
4. Lower each function with its lambdas as it is typed and release its body. Census at each collection, peak and
   allocation, measured against this ADR's table. Measured and not adopted (below).

## Step 4, measured

Built in three parts: typing fills lowering's facts as it makes each type (4a); objects are made from those facts (4b);
each function and its lambdas are lowered as typing finishes them, and their typed statements are released (4c). Two
problems had to be solved for the output to be byte-identical, with `--check-reuse` lowering every function again at
publication and comparing:

- Lowering asks typing for a type's generic owners when it finds no alias for the type, so the result does not
  depend on which body asked first.
- A cold build also types a selection, and demand typing walks finished bodies to find more bodies to type, so a
  body records what it reaches before its statements are released.

The frozen self-compile, against step 3 (4b's parent):

| | step 3 | step 4 | step 4, syntax bodies released too |
|---|---|---|---|
| live at the end of typing (collection 2) | 358 MB | 378 MB | 348 MB |
| mapped at collection 2 | 1071 MB | 1258 MB | 1258 MB |
| peak resident | 1477 MB | 1606 MB | 1571 MB |

- The typed trees go (about 70 MB by owner), but the IR of the same functions takes their place: about 71 MB, of which
  39 MB is the row data itself (778,000 rows) and 10 MB the column objects. The IR is not padded; packing a body's
  columns was already measured as no gain (`IR_CORE_COLUMNS.md`).
- Releasing the syntax bodies of typed functions as well puts the live data below step 3's. Generic functions, methods
  of generic classes and interface defaults keep theirs: they are typed again later, or share their statements.
- The peak still rises, because it follows allocation between collections and HashLink keeps the pages it maps. A
  one-shot compile collects after typing (`phaseCollections`), which separates typing's allocation from lowering's.
  Lowering during typing moves its allocation into the window before that collection: pages of the 32- and 40-byte
  size classes grow by about 100 MB while their live data falls.

So on HashLink, lowering during typing trades live data for allocation in the same window, and loses. The cut to make
is in allocation per window: less garbage made by typing and lowering, or pages handed back after a phase collection.
Steps 1 to 3 stay: lowering is a pure step whose output does not depend on order, which a parallel lowering needs.
Step 4 can come back once allocation per window, not live data, no longer sets the peak.
