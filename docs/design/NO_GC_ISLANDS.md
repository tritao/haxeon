# No-GC islands (design note)

Status: designed 2026-12-28. Phase 1 has landed: the `@:noGc` mark, its checker (`E1038`,
`src/compiler/types/analysis/NoGcIslands.hx`), the marked parts of the standard library, and an arena that
grows without the collector. So has the audit of the optimized code (section 4, `src/compiler/ir/analysis/IrNoGcAudit.hx`), on
HashLink and on both Wasm targets, with the same answer in development and for release. A program
without a collector (section 7) is a proposal.

**Problem.** An audio callback, a render or physics tick or a parser's inner loop must not allocate on the collector's heap: one
hidden box per sample is a collection sooner or later. Whether code allocates is not visible in it, and is lost by an edit three
calls away.

**Decision.** A function can be declared a *no-GC island*. The compiler rejects (`E1038`) each expression in it that could allocate
on the collector's heap, and each call of a function that is not an island. Structs and enum values are values the optimizer keeps out of the
heap: after the last pass the compiler looks at each island again, and one it left in a box is the same error. The caller, the program and the library stay ordinary
Haxeon.

**Why islands, not a program without a collector.** The collector is the right default for the rest of a program: the code that
loads a patch, builds a scene or reports an error is not hot and is simpler with it. A global mode would split the library in two
and need ownership in every signature. An island needs neither: it borrows what its caller allocated. The same mark is what a tiny
standalone or Wasm kernel would be made of (section 7).

## 1. The mark

```haxe
@:noGc function mix(voices:Array<Voice>, out:ArenaSlice<Float>):Void { ... }
@:noGc final class LowPass implements Filter { ... }   // all of its methods and its constructor
@:noGc extern function fast_sin(x:Float):Float;        // a promise about C code, which nothing checks
```

It goes on a function, a method or a constructor, or on a class, struct, abstract or interface for all of its methods. A closure
cannot have it. On an `extern` it is the author's word.

It is a contract for overriding: a method that overrides or implements a `@:noGc` one must be declared so too, itself or by its
class, since a call through the base may reach it.

## 2. What is rejected

| Use | Why |
|---|---|
| `new Class(...)` | an object |
| An array, map or structure literal, a comprehension, `push`, `unshift`, a map write or read, other collection methods | makes or grows a container, or boxes a key |
| String `+` and interpolation, `substring`, `charAt` and the like | a new string |
| Conversion to or from `Dynamic`, a structure or a function type, and to an interface; a type test | boxes |
| `Null<Int>`, `Null<Struct>` and the like in a static field, an array's element, an enum's payload, an erased generic or a native function's arguments | held in a box there ([ADR 0023](../adr/0023-nullable-scalars-unboxed.md)) |
| A method that may change its receiver, called on a `Null<Struct>` | boxed: copy it to a local of the struct's own type first |
| A closure, or a function used as a value | see below |
| `throw` | the exception and its stack trace |
| `try` | 16 bytes each time it is entered: catch in the caller |
| `async` | the state machine is on the heap |
| A call of a function that is not `@:noGc`, or of a function value | not verified |
| A whole struct assigned to a static field | boxed: assign its fields |
| `items[i].method(at)` that takes or returns a `Null<Struct>` | boxed: copy the element to a local first |
| A struct or an enum value that is still in a box after the optimizer | section 4 |

**Closures that do not escape** are often removed by the optimizer, and then allocate nothing. That depends on inlining, so an edit
of the callee would change it. A verified island cannot rest on it, and all closures are rejected.

## 3. What is allowed

- Arithmetic, comparison, control flow, loops over ranges and arrays, `switch`, `defer`, and `scoped var` when `dispose()` is `@:noGc`.
- Structs: made, passed, returned, copied, changed, also in a loop (`sum = sum.add(v)`) and as an array's element (`items[i].add(v)`). A struct's generated constructor needs no mark when its defaults are literals.
- `Null` of a number, a `Bool` or a struct, in locals, arguments, results and a class's fields: a flag and a value, on no heap. `??`, `?.`,
  `== null` and a check that narrows one make no box.
- Enum values: a case without a payload is a number, and `Ok(x)`, `Err(e)`, `Some(x)` or a case of a small enum of your own is a number
  and its payload, in locals, arguments, results, fields and `switch`. `try` on a `Result` returns the error and makes nothing.
- Fields of objects that exist, elements of arrays that exist, `Bytes` reads and writes. Matching an enum value and reading its payload.
- String literals, `==` and `length`.
- Calls of `@:noGc` functions, generic ones included: they are checked as written and again for each specialization.

**Failing.** The body of a `@:noReturn @:noGc` function is not checked: it is how an island gives up.

```haxe
@:noReturn @:noGc function badRate(rate:Int):Void
	throw Exception('no such rate: $rate');
```

It allocates its message, but the island has ended by then. An index out of bounds, a null access and a division by zero are the same: they
leave the island and allocate the exception. An island that runs to its end allocates nothing.

**Library marks.** `Math` but `random`; the arithmetic methods of `Int`, `Float` and `Int64`; `Bytes` reads, writes, `fill`, `blit` and
`compare`; `bytes.view()` and `MappedFile.view()`; `BytesView` but `getString` and `toBytes`; `StringView` but `toString`, and `String.view()`; `ArenaSlice`; `ArenaList`; and `Arena`, all but its
constructor.

**Defaults.** A method call passes an argument that has a default as `Null<T>`, since the method that runs fills it in
(`DefaultArguments`). That is a flag and a value too, so an island calls a method with defaults and leaves arguments out or gives
them: `bytes.view()`, `arena.allocBytes(n)` and `arena.allocBytes(n, 64)`.

**Arenas.** The same `alloc<T>` and `allocBytes` serve an island and any other code, whether or not the arena has to
grow:

| | On the collector's heap |
|---|---|
| `Arena(capacity)` | the arena, and all the objects its chunks will ever be read through: 16 for the default capacity |
| An allocation, `save`, `restore`, `reset` | nothing |
| Growing by a chunk, `trim`, `dispose` | nothing: memory of 64 KiB or more is the system's (`mmap`, `VirtualAlloc`), less is `malloc`'s |

- **Why the objects come first.** A view reads through a `Bytes` object, which the collector must know: it keeps the arena's memory while a
  view is left. The arena makes them empty when it is made, and growing points one at a new chunk. Their number is bounded because
  each chunk is at least twice the last, and an arena holds less than 2 GiB: 32 at most.
- **A system call is not an allocation**, but it takes time. An island with a deadline is given an arena as large as it needs.
- **A collection is possible.** An arena dropped without `dispose` keeps its memory until the collector finds it. So the chunk that
  takes all arenas past 256 MiB runs a collection first.
- **On Wasm** there is no memory but the collector's, and a chunk is that. The mark holds for the rules there, not for the count.

## 4. The audit of the optimized code

The check of section 2 reads the program as typed, and does not depend on the build. It cannot tell whether a struct or an enum value stays out of the
heap: the optimizer decides that. So after the last pass that makes or removes an allocation, `IrNoGcAudit` reads each island that is
left, and the generated helpers it calls. An operation that allocates is `E1038`, at the source it came from:

```
"mix" is @:noGc but keeps a Vec in a box the optimizer could not remove: assign its fields, or pass its parts
```

- **What cannot come back is not counted**: a block whose every way leads to a `throw` or to a call that does not return.
- **Copies are audited too**: a specialization, and a copy that takes structs in registers. The error names the function as declared.
- **An island inlined into all its callers** is kept until the audit when something in it allocates, and judged as written.
- **An island nothing reaches** from the program's entry is not compiled, so it is not audited. `@:keep` makes a library's test of one mean something.
- **A result taken whole.** A call through a function value takes a struct in a box, which is the caller's: it is an error when an island makes the
  call, and none when other code does.
- **Development and release agree.** What a release build's last cleanups do for the whole program, a development build does for the
  islands alone (`no-gc-argument-clones`, `no-gc-cleanup`); a program without one pays nothing for it. The other way round, a release
  build folds no read of a field nothing writes inside an island that would fail without it: a development build cannot.
- **Wasm is audited in its backend.** Structs become registers there only in the layer that `WasmScalarAbi` and `WasmFlattenValueFields`
  make for the target, so `WasmNoGcAudit` reads the bodies of that layer, just before they are lowered. What it accepts was counted at 0
  allocations on wasm32 and Wasm GC, in both modes (`tests/compiler/NoGcIslandsMain.hx`).
- **HashLink and Wasm may differ** where one of them alone needs a box. The uniform tests found no program that Wasm rejects and
  HashLink accepts, but nothing proves there is none: build an island for each target it is meant for.

What it reports in practice:

- A value of a recursive enum (`Cons(1, tail)`), and its case without a payload, which is an object the first use makes.
- A struct local that a `defer` reads and the function assigns whole.
- A value of an enum that some code of the program converts to `Dynamic` or throws: such an enum is kept in objects throughout.
  A class behind an interface with a method that returns a struct is no such case: its enums, in fields, methods and the interface's own
  signatures, and its `Result<Struct, Int>` stay unboxed.
- A struct's method with a default that returns a nullable *number* (`Null<Float>`). On Wasm only its calls on a struct in a class's field
  are errors; one that returns a `Null<Struct>` makes no box.

**`haxeon check` and the editor run it too**, and report the same errors at the same lines as the build (`NoGcCheck`). The audit runs in
the session that analysed, on the bodies it typed: there is no second compiler, nothing is parsed or typed again, and the session keeps none of the
code. It has two ways to an answer:

- **The islands alone** (`NoGcScope`). An island calls only islands and generated code, and the optimizer decides from its callees how a function
  takes and returns structs. So the islands, what they call and the types they name are lowered as a small program and optimized as a build
  does it. If none allocates there, none does in the build. Where other code has a say, the typed program is asked:
  - *An enum with payloads* that does not hold itself is unboxed only if no code lets it escape. `NoGcEnums` finds the functions that name a type
    leading to the enum, makes the IR of those alone, and asks the build's own decision (`IrInlineEnumEligibility`) of them. Its answer is
    "unboxed" or "not known", never "boxed".
  - *A call that classes override, or through an interface,* is one of islands too (section 2), so the classes below are taken in with their methods.
  - *An island that takes or returns a struct or a nullable number* has another form where it is used as a value or called through its class's
    table. The islands are judged with those uses and without them, and the answer stands when both are the same.
  - *An island that nothing calls* is not in the build. If the islands do not all pass, those of the project that no typed code names are left out.
- **The whole program** (`NoGcCheck.wholeProgram`), lowered on a copy of the session's state that is then dropped. What it told of the code around
  the islands is kept while that code is the same, so that further edits of the islands are judged alone again. It is left for:
  - The first time an island is found to allocate, unless it is `@:keep` or `@:expose`: that is an error only if the program reaches it. A call in the
    typed program does not show that, as the optimizer may remove it (a condition that folds, a branch never taken), and to know it is to lower and
    optimize the callers. Where only code the program never reaches calls it, the build has no error to remember, and each edit asks again.
  - An enum that is not proven unboxed. Either the program does box it (it becomes `Dynamic`, is thrown or printed), or a pass gives a form of its
    own to what holds it: a generic class, an anonymous structure, an observable class, a struct with an interface, an override with another
    signature. No enum is proven where reached code asks for enums by reflection (`Type.getEnum`, `Type.enumParameters` and the like), nor one
    that more than 3000 functions lead to.
  - A call through an interface that a struct or a generic class implements, and an island whose two forms differ.
  - Wasm, always: its backend moves structs out of their objects. So is an instrumented build.

  A program that fails tells nothing of its enums, so while an island fails *because* its enum is boxed, each edit lowers the program again.

With `--check-reuse` a check takes both ways and fails if they differ. Which programs are audited:

- **Only a program with an island of its own is audited**: one of its modules outside the standard library must declare a `@:noGc` function
  (comments and strings do not trigger it). The standard library's own islands do not count. Any other program costs one search of each new source text.
- **A program that does not type** reports its typing errors first, and is audited once they are gone.
- **A library, or a file no entry reaches**, has no build to agree with. On HashLink each of its islands is compiled as if called from outside, and
  judged as written; a generic one is judged only for the types its program uses it at. On Wasm only what the program keeps is.
- **An error of another kind** that only the build finds is left to the build.

**Where it does not run.** The mark is still checked as in section 2, but nothing is audited:

- A live build, which `haxeon run --watch` makes: a call through an interface or of an overridden method passes and returns its nullable
  numbers in boxes, so that a reload may replace the method (ADR 0023). **Accepted, and boxes there only**; the live build warns (`W1012`)
  at each such call of an island. A plain build of the same program makes none. Not boxed even there: `Null<Bool>`, `Null<Struct>`, an
  omitted default or the constant null, and a method nothing overrides called on its class.
- `--no-inline`, a debugging switch, boxes in more places.

A struct that holds another, at any depth, and a generic struct of numbers or structs (`Pair<Vec2, Int64>`, `Box<Box<Vec2>>`) cross a call that is not inlined, and come back from it, as their fields, also as `Null` of one (`tests/programs/struct-generic-nested-zero-alloc.hx` holds that at 0 objects and 0 bytes).

The audit knows the operations of the compiler's IR and the runtime's natives. A function declared `@:noGc` on an `extern` is still a promise. A
test counts, as `tests/programs/no-gc-island.hx` and `tests/programs/unboxed-result-structs.hx` do:

```haxe
var before = Collector.allocations();
island();
if (Collector.allocations() != before) ...
```

The guarantee was measured on HashLink, in the VM and as native code, and on Wasm by the counters of its allocators.
`tests/compiler/DispatchDefaultArgumentsMain.hx` too counts no allocation there, on wasm32 and Wasm GC, for nullable numbers and structs in
loops, calls, defaults, struct methods and interface calls, nor for generic and nested structs in calls.

## 5. Cost

A function without the mark costs the lookup of its metadata; its body is not decoded. A marked one is walked once, and once more for each
specialization. The mark is part of a function's signature and of a type's header, so an incremental build checks a caller again when a mark it
read changes, and only then. The override check looks at classes only when some method is marked.

The audit reads only marked functions, and none in a program without one. In a session its answer is kept as a pass's result is: with the
function's optimized body and what was read of the functions it calls, so an edit audits again what it changed. A function that
fails keeps no answer, and fails again until it is changed.

What `haxeon check` and an editor pay, measured on a copy of Haxeon's own sources (about 1000 modules) with one marked function in the
program. Times are of the whole command, on a machine with other work, so they vary by a few hundred milliseconds:

| | Time | Memory held after it |
|---|---|---|
| Edit, no marked function in the program | 0.3 s | about 610 MB |
| Adding the mark | 0.5 s | about 650 MB |
| Edit of the marked function | 0.3 to 0.8 s | about 635 MB |

The audit itself is about 20 ms of that when the marked functions can be judged alone. When they cannot (section 4), the session lowers the
whole program: 5 s at best on the same sources, up to 20 s on a busy machine, and the process keeps the larger heap.

What the marked function uses, on Haxeon's own sources with a probe that marks one function (1381 modules, HashLink, 2026-12-28). Each cell is the
analysis with the audit: the first check after the mark was added, then an edit of the function, then the heap. *Before* is with whole programs for
every payload enum, overridable call and use as a value; single runs on a shared machine:

| The marked function uses | Before | Now |
|---|---|---|
| numbers only | 0.8 s, 31 ms, 760 MB | 0.6 s, 40 ms, 758 MB |
| `Result<Struct, Error>` | 9.7 s, 9.7 s, 1.9 to 2.5 GB | 0.9 s, 40 ms, 801 MB |
| an overridden method and an interface's | 11.5 s, 10.8 s, 2.0 to 2.6 GB | 1.5 s, 56 ms, 871 MB |
| a function that is also used as a value | 11.1 s, 10.8 s, 2.0 to 2.5 GB | 0.6 s, 47 ms, 769 MB |
| an object: it fails, and is called | 9.3 s, 32 ms, 2.0 GB | 8.5 s, 47 ms, 2.0 GB |

That "nothing is proven that a build boxes" was tried on all of `tests/programs` (975 programs, 54 of which that experiment could not lower): 3646
enums proven, 114 unboxed by the build and not proven, none proven and boxed. On Haxeon's own sources 49 of the 52 unboxed enums are proven.
`--check-reuse` compares both ways on every program it checks.

## 6. With the other marks

They are independent, and each says one thing:

| | Says |
|---|---|
| `@:noGc` | what a *function* does: it does not allocate |
| `@:borrowedView` | what a *value* may do: it does not outlive its memory |
| `T:Portable` | what a *type* holds: no references, so its bytes can live anywhere |
| `Arena` | where scratch memory comes from |

An island takes its arrays, arena and mapped view as arguments, works on `Portable` structs through borrowed views, and gives the arena
back with `defer arena.restore(mark)`.

## 7. Phase 2: a program without a collector

A release executable of one `@:noGc` function and a `main` that calls it, Linux x86-64, 2026-12-28:

| | Bytes |
|---|---|
| Executable, as built (compressed debug information, no symbols) | 410,328 |
| Stripped | 392,560 |
| Code and data from `gc.c` in it | 174,349: 46% of the 377,762 loaded |
| Zero-initialized memory from `gc.c` | 1,245,450 of 1,266,060 |

`no-gc-island.hx`, which also uses files, arenas and exceptions, is 607,224 bytes, 558,504 stripped, with 177,985 from `gc.c`. Marking functions does
not change these numbers. The executable's `hlc_main.c` calls `hl_global_init` and `hl_register_thread`, reads the module's image, and makes the
runtime's own objects before `main` (20 objects, 936 bytes), so the linker keeps the collector whatever the program does.

Proposal: **`--no-gc-runtime`.** For a program whose `main` is an island: start without the collector, link a stub that stops the program on
any allocation, and drop `gc.c`. The upper bound is the table's: about 170 KB of file and 1.2 MB of zeroed memory. Startup's own
allocations, and the code that reads the module image, must go first.
