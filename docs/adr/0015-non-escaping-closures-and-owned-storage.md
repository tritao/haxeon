# 15. Non-escaping closures, owned storage and pointer-free layouts

Date: 2026-12-03

## Status

Proposed. Item 1's rule is implemented as an error, after its migration across the repository (Implementation, step 2).
Frame-allocated closures are not pursued: the closures they would cover are better removed by inlining (Implementation,
step 2, "Not pursued"). It narrows two entries of
[LANGUAGE_ROADMAP.md](../design/LANGUAGE_ROADMAP.md), "Move-only types and parameter ownership" and "A collector-free
subset", to what can be checked and pays now. It is the compile-time track of
[COLLECTOR_PLAN.md](../design/COLLECTOR_PLAN.md), decision 10.

## Context

The aim is memory management with the least overhead.

Every scheme that runs at run time pays on every program:

- **Tracing** pays in pauses proportional to the live data that holds pointers, and in memory held between
  collections. On the UI, a collection is a fixed mark of the live heap. Making `Bytes` pointer-free, so the marker
  skips it, cut that mark by about a third: data the marker does not scan costs nothing.
- **Reference counting** pays on every pointer store, through a barrier that logs or counts, and needs a tracer for
  cycles besides. C++- and Swift-style counting of locals is ruled out by COLLECTOR_PLAN decision 1: exceptions
  through `setjmp`, cycles, atomic counts, and conservative stacks.

Only work done ahead of time costs nothing at run time: values never allocated, allocations proven not to escape, and
buffers freed by their single owner. The compiler already does part of this:

- scalar replacement of non-escaping value-class instances (INLINING_AND_VALUE_TYPES.md);
- flat structs stored inline and passed without allocating;
- `scoped var` and `defer` for deterministic cleanup.

Three kinds of allocation remain that nothing proves short-lived:

- **Closures passed to calls that only call them:** `sort`, `forEach`, `filter`, tree visits, `withLock`, timing
  scopes. Each closure and each variable it captures is a heap allocation. An escape analysis cannot remove them across
  an interface call, a native or a function it does not see. And a fact inferred from a body changes when that body is
  edited, which forces the callers to be recompiled.
- **Storage replaced on growth:** an array's storage when it grows, a map's table when it rehashes, a string builder's
  buffer. Each has one owner, but only a collection reclaims it.
- **Live data kept as object graphs** that every mark must walk.

ARENAS.md set aside explicit container ownership, because it needed non-escape annotations across the compiler and the
standard library. This ADR avoids that cost three ways:

- it fixes the default for one kind of parameter, closures, instead of annotating values;
- it keeps ownership inside the standard library's own containers;
- it leaves live-data layout to measurement.

## Decision

1. **A function-typed parameter does not escape, unless it is marked `@:escaping`.** This is Swift's rule.
   - **What the callee may do with such a parameter:** call it, or pass it to another non-escaping parameter.
   - **What is a compile error:** storing it in a field, array, map or global; returning it; throwing it; capturing
     it in a closure that escapes; converting it to `Dynamic`; or passing it to an escaping parameter.
   - **What escapes regardless of the default:**
     - fields and locals of function type;
     - `Null<F>` and optional function parameters;
     - a type parameter instantiated with a function type;
     - `Dynamic`.
   - **The rule is part of the method's type.** An interface method declares it, an override must match it, and a
     function value's type carries it: a non-escaping function type converts to an escaping one only by a check of its
     origin, as for any other parameter use.
   - **The error names the fix.** The compiler offers adding `@:escaping` to the parameter, and a migration command
     applies that across a codebase where a body stores the closure.
   - **The rule is checked where callers rely on it, and a package's choice elsewhere** (amended 2026-12-04). The
     standard library and Haxeon's own packages check it. Other code (a program, an application, its kits) mostly stores
     the callbacks it is given, and the closures that would be allocated in a frame are those it passes to the standard
     library's parameters, which stay checked. So a package says which rule its parameters follow
     (`closureParameters`), and a project's default is that they may escape:
     - in an `"escaping"` package an unmarked function-typed parameter is escaping, in its declarations, its lambdas typed
       against no function type, and the function types it writes. The bit is really set, so what callers rely on stays
       true, and frame allocation never takes such a parameter for borrowed;
     - the mark counts only on an argument that is a function, so the function types such a package writes are the types
       every other package writes;
     - where such a method overrides or implements a checked package's method, the method's callers may pass a borrowed
       closure: the body is checked against that method, and keeping the parameter is `E1034`;
     - a lambda typed against a function type takes that type's marks, whichever package wrote it.
   - **Backends allocate a closure passed only to non-escaping parameters, and its captured variables, in the caller's
     frame.** On Wasm GC the engine allocates every closure, so only the rule applies there, and programs behave the
     same on every target.

2. **Owned storage inside the standard library: `@:owned` on a private field.** *Superseded: storage is freed by the
   runtime, not marked in the language.* Array and map storage grows in native code, where no field exists to mark,
   so the runtime frees replaced storage itself (COLLECTOR_PLAN O4). The original text follows.
   It is not a feature for code outside the standard library, and the compiler rejects it there.
   - **What it marks:** a field that holds the only reference to its block, such as array storage, a map's table, or a
     builder's buffer.
   - **The check:** reads of the field may only index it, pass it to native operations declared as borrowing their
     buffer (item 3), or move it out with `take()`, which empties the field. The field is private, so the check is local
     to the class.
   - **Freeing:** assigning the field frees the block it replaced, and disposal frees the current block, both through a
     new runtime call, `hl_gc_free_block`.
     - On HashLink, the block goes back to its page's free list, or to the line heap after COLLECTOR_PLAN phase 3,
       without a collection.
     - On Wasm GC it does nothing.
     - On Linear32 it goes to that collector's free list.

3. **Natives keep their contract in the FFI declarations.** Byte-buffer arguments are already declared there as
   borrowed, mutable or output buffers. A native that keeps a reference past the call says so in the same place.
   There is no separate annotation for natives.

4. **Pointer-free layouts are a design rule, measured rather than annotated.**
   - Long-lived data in the core libraries is kept as flat arrays of scalars and structs, with indices or generational
     handles instead of object graphs.
   - The heap census reports live bytes by type, scanned or not. Its largest scanned types are the work list.

5. **`hl_gc_free_block` from natives or `unsafe` code** covers buffers whose ownership item 2 cannot express.
   - A verify mode, `HL_GC_FREE_VERIFY`, like `HL_GC_YOUNG_VERIFY`, poisons freed blocks and keeps them until the next
     full mark, which reports each one still reached (`=2` stops the program). A stale word on a stack can reach a
     freed block too, so a report is a lead, not a proof.
   - The GC suites and the UI soak run with it on.

6. **No general annotation for objects that do not escape.** Objects passed to calls the compiler sees are handled by
   inferred escape summaries (ARENAS.md, open decision 1). An object annotation is added only if the census shows
   allocations that only it would remove.

7. **The syntax is metadata, one form.**
   - Haxe already gives meaning to metadata such as `@:generic` and `@:native`.
   - The compiler's own sources can carry it while they still build with stock Haxe (ADR 0006).
   - There is no keyword twin. If move-only types come later, they take Swift's matching words, `borrowing` and
     `consuming`, as metadata too.

8. **Not in this ADR:**
   - move-only types, `inout`, stored borrows, owned strings, and a second set of containers;
   - any change to what code without function-typed parameters means.

## Consequences

- **Run time:** nothing is added, neither barrier, count nor check. Closures passed to non-escaping parameters no longer
  allocate on HashLink and the C backend. Replaced storage is freed when it is replaced.
- **Collector:** the heap reaches the trigger less often, and pointer-free live data shortens every mark. If counting
  is ever adopted, frame closures and owned blocks need no counts.
- **Source:**
  - Every function-typed parameter that is stored gets `@:escaping`: signal and event connections, timers, futures and
    their continuations, reactive scopes, and callback registries. The marking documents what the API does.
  - Haxe code brought in compiles as it is: a project's packages default to `"escaping"`. Only a package that asks for the
    checked rule (`closureParameters = "borrowed"`) marks what it keeps.
- **Compiler:**
  - The parser and `AstArgument` gain metadata on arguments; today the parser expects an identifier there.
  - The typer carries the escaping bit in function types and checks the uses above.
  - The backends need frame storage for closures: the HashLink JIT, the AOT C backend, and Linear32.
- **Incremental builds:** a caller depends on a declared bit of the callee's signature, not on its body, so editing a
  body never forces callers to be recompiled.

## Alternatives considered

- **Non-escaping only when annotated (`@:noEscape`):** no migration, but every core API has to opt in, and annotations
  with opposite meanings would coexist with item 6. Kept as the fallback if the measurement below shows the migration
  is too large.
- **Escape inference only:** no source change, but it stops at interfaces, natives and code it does not see, and a body
  edit changes its callers' code.
- **Deferred reference counting (LXR, COLLECTOR_PLAN phase 5b):** safe and needs no annotations, but every pointer
  store pays. It remains the plan's option after phase 4.
- **Trusted, unchecked annotations:** one mistake becomes a use-after-free in a core library that every program
  inherits.
- **Full ownership (Rust-like):** a second language beside Haxe's. The roadmap's collector-free subset records it as not
  planned as a whole.

## Implementation

1. **Measure, with no behaviour change:**
   - a lint count of function-typed parameters whose closure escapes, across std, packages/ui, the editor and the
     compiler;
   - the share of per-frame UI allocations and per-edit server allocations that are closures passed to calls that
     only call them;
   - the census of scanned live data (COLLECTOR_PLAN O1).

   Item 1 is adopted if the escaping parameters number in the low hundreds or fewer. Otherwise the fallback above is
   used.

   **Measured** (a lint rule of the time, which reported every function-typed parameter that is not only
   called; generic functions through the specializations their users instantiate):

   | Code | Function-typed parameters | Only called | Passed on | Captured | Stored, returned or converted |
   |---|---|---|---|---|---|
   | Compiler (the modules the self-build types) | 359 | 175 | 89 | 40 | 55 |
   | packages/ui | 143 | 17 | 26 | 14 | 86 |
   | Language server (src/editor) | 11 | 3 | 5 | 1 | 2 |
   | std (what its files instantiate) | 18 | 9 | 1 | 0 | 8 |
   | **Total** | **531** | **204** | **121** | **55** | **151** |

   The parameters to mark `@:escaping` are the last column, plus those captured or passed on to an escaping parameter:
   between 151 and 327. That meets the count gate.

   The allocation side is small:
   - In the explorer soak (1000 frames, allocation census), every closure and closure environment together is 4.5% + 4.5%
     of allocations by count and 4.4% of bytes, about 207 a frame.
   - In a small project's build on the compile server they are 1.2% by count and 0.8% of bytes.

   Those are upper bounds, since the census counts every closure and not only those passed to parameters that only call
   them. In the UI most function-typed parameters are stored: event handlers, builders and connections, which escape
   under either rule. So the check is affordable, but frame-allocated closures would remove at most a few percent of
   allocations. The checked rule went ahead (step 2); backend frame storage did not ("Not pursued" below).
2. **Item 1:**
   - parser and AST support, and the typer's check, as a warning, with the migration command;
   - then the check as an error;
   - then frame-allocated closures in the backends, measured with the existing allocation censuses (not pursued).

   **Done: the rule as a warning.**
   - Arguments take metadata in declarations and in function types (`(@:escaping f:() -> Void) -> Void`). The escaping
     bit is a flag of `TFunction`, beside the optional one. A function that keeps an argument does not convert to a type
     that does not, and the reverse converts. An override or interface implementation may drop the mark but not add it.
   - `ClosureEscapes` checks each body as it is typed and warns `W1008` at the use that keeps a parameter, with a fix
     that marks it. A caller reads the callee's declared marks, never its body, so editing a body changes no caller.
   - A lambda passed to a parameter that does not keep it, or a local function the body only calls (itself included),
     is borrowed too, and so are the parameters it captures.
   - `haxeon lint --fix --only escaping-closure` was the migration command.

   **The migration.** Each warned parameter was judged rather than marked by rule. About 230 are marked: handlers,
   listeners, builders, lazy iterators, futures, deferred callbacks, and passes, stages and memos configured by closures.
   Fifteen designs changed instead, because a helper object stored a callback only for the length of one call:
   - data in place of a predicate: the demanded-bodies walk takes the invalid sets, the reached-bodies walk the class
     table, the receiver-mutation proof builds its class's field tables once;
   - a reference to the owner in place of bound methods: text-editor paragraph records (two closures fewer per
     paragraph), the layout locator, the nullable-scalar flow;
   - a search that overrides a method in place of a stored test (`AstScan`, `GenericTypeWalker`);
   - small interfaces in place of bundles of bound methods (`ClosureNames`, `IrCopyElisionCallees`, `PurityNames`);
   - `IrOperands.anyValue` over `count`/`at`, and the escape reach walking its lists in one call instead of handing back
     a closure.

   It also found contracts that kept a callback without saying so: an agent tool's `execute(done)`, which completes later;
   a property editor's `build(apply)`, whose controls keep `apply`; a host's close request, which may close later; the
   scrollbar controller's `afterBuild`. RPC's injected `clock:Void->Float` became `std.time.TimeSource`.

   **Done: the check as an error.** `E1034` names every parameter a function keeps without the mark, each with its fix,
   in one error. It has no level and no `@:noWarning`, being a rule of the language. The migration command went with the
   warning; the error's fix marks a parameter in an editor.

   **Done: the rule per package** (the amendment to item 1). `closureParameters` in a manifest, `"escaping"` by default and
   `"borrowed"` in Haxeon's packages, becomes `--escaping-closures=DIRECTORY` for each source root of a defaulting package. The module analyzer
   tells the parser, which marks every argument and function-type argument of such a module as escaping by default
   (`AstArgument.escapesByDefault`); the standard library never is. Function-type equality, assignability, the semantic hash
   and type spelling compare the mark only on function-typed arguments. `DeclarationIndex.contractBorrowed` finds the checked
   method a default-escaping parameter stands for, walking the class's ancestors and interfaces, and `BodyTyper` checks the
   body against it. Materia, the first project to build on it, needed no marks where the checked rule gave it about 140
   errors in its application alone. `EscapingByDefaultMain` covers each case.

   **Not pursued: frame-allocated closures** (decided 2026-12-05). Measured again in the explorer soak, after the showcase
   moved onto the UI host (frames 400 to 999 of 1000, allocation census):
   - closures and their environments are 10.7% of allocations by count (5.4% closures, 5.3% environments) and 4.7% of
     bytes, about 214 a frame;
   - 56% of the environments are lambdas passed to `BuildContext.withScope` and `withStyleParent`, which set a field,
     call the lambda once and restore the field; most of the rest are handlers and builders that are kept, and escape
     under either rule.

   The lambdas that frame storage would cover are those called once by a small function that only calls them, and for
   those inlining does better: inline the function, then inline the call of the lambda it now sees, and neither the
   closure nor its environment is made, with no runtime storage, no rule for what a frame may hold, and no backend work
   per target. That is inlining that enables a rewrite, as ADR 0026 decision 3 keeps in the IR. The IR inliner does not
   yet inline a call of a closure made in the same body, so an `inline` function taking a lambda still allocates both;
   that capability is the follow-up, not frame storage.

   **Open:**
   - An object made in a call and never let out of it cannot hold a borrowed closure: storing one in its field counts as
     keeping it. The interfaces above work around that. Accepting such fields would need the object's own escape to be
     inferred within the body (item 6), and is not planned, frame-allocated closures being given up.
   - Closed holes in the check:
     - constructors: an enum case taken as a function value and a struct's memberwise constructor store their arguments,
       and mark them escaping, so a borrowed closure passed to either is `E1034`, and a case does not stand for a function
       type that promises not to keep its argument;
     - marks inside a callback's own arguments: a value converted already compared them by variance, but an override or
       an interface implementation needed its argument and result types equal. They now compare as a value converts
       (`TypeRelations.standsInSignature`): one level down the direction flips, so an override may mark its callback's
       argument `@:escaping` where the inherited method did not, and not the reverse. Inside any other type (`Array<F>`)
       marks still compare exactly.
   - The API documentation model does not show the mark yet.
3. **Item 2:** superseded by runtime freeing (COLLECTOR_PLAN O4). The allocator interface, `hl_gc_free_block` and the
   verify mode are in the fork.
4. **Item 4:** COLLECTOR_PLAN O2, driven by the census, one conversion at a time.

Not verified while writing:

- where array, map and buffer growth happen on each target;
- how much of the UI's scanned live data is in types the core libraries own.
