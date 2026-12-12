# Interface values: one model on every backend

Status: plan step 0 (the call-cost measurements), the IR's `ClassId` with persistent class ids (`IrClassIds`, implementation log 1) and
every plan step (implementation logs 2 to 6: every backend calls the same dispatch entries, classes carry no interface cache fields, and
the tests and the allocation gate guard them) is done. Direction from dev-71: **an interface value is the object itself, and a call dispatches through the
class**, as the Wasm backends already do. HashLink virtuals stay only for structural and anonymous types and for Dynamic views that need them.
Target: `InterfaceMountRepro` allocates 0 bytes for the conversions on HashLink, Wasm32 and Wasm GC. Met: its in-repo form,
`tests/programs/interface-view-allocations.hx`, allocates nothing on all three (implementation log 6).

## What happens today

- **IR.** `TToInterface` lowers to `ToVirtual(output, object)` with an output of type `Virtual(Interface)`. A call is `MethodCall` on a
  `Virtual` receiver. A test or cast to an interface is `__std_is_of_type` / `SafeCast` with a type argument.
- **Wasm32 and Wasm GC.** `toVirtual` keeps the class reference: a conversion allocates nothing. A call on a `Virtual` receiver is a closed-world
  dispatch over the implementors (`WasmFunctionLower.virtualTargets`): select the implementation from the object's class, call it directly. With no
  implementor the call lowers to `unreachable`.
- **HashLink.** `ToVirtual` becomes HL's `OToVirtual` (`hl_to_virtual`, `vendor/hashlink/src/std/obj.c`), which allocates a `vvirtual`: type, wrapped
  value, `next`, and one slot per interface member (24 + 8 n bytes: 32 for one method, 40 for two, as measured). `HlLower.interfaceSlotsFor` gives a
  class an unnamed field per interface it implements where the virtual is cached, so a second conversion of the same instance allocates nothing;
  the first conversion of each instance does, and so does an instance that is converted once. The repro converts 1,024 instances once to two
  interfaces: 2,048 virtuals, 73,728 bytes (`reference-interface-gap.md`). The cache field also adds 8 bytes to every instance per interface.
- **Cost of a call.** A call through a virtual is not cheap on HashLink: see the microbenchmark below (22 ns against 1.5 ns for a method table).

## The model

An interface value has the representation of its object (`Obj`). The IR keeps `Virtual(I)` as the *static* type so verification, dispatch and
tests know the contract, but `ToVirtual` between an object and its interface is a no-op on every backend (a retype), and `MethodCall` on a `Virtual`
receiver is lowered by selecting the implementation from the receiver's class:

- **Closed-world dispatch entry.** One generated function per (interface, method): `$typed-dispatch:<length>:I:m:<digest>(receiver, arguments)`; the existing
  `IrTypedDispatch` entries are the home of this (they already exist for value interface calls). Its body switches on the receiver's class
  id and calls the implementation directly. The arm of an implementor that is never constructed ends in `Unreachable`; so does the default.
  The Wasm backends do the same switch inline at the call site today; moving it into the entry lets HL and Wasm share it and lets calls inline
  the entry when it has one arm.
- **No per-instance cache.** The unnamed interface field in each class goes away (smaller instances, one fewer write per construction).
- **Structural and anonymous types** (`Virtual` of a structure, `{x:Int}`) keep HL virtuals. An *interface* type never is one.

## Semantics to preserve, one by one

1. **Identity and `==`.** Today `==` on two virtuals unwraps both (`hl_dyn_compare` on `value`), so two views of one object are equal, and a virtual
   equals its object. With the object as the value, `==` is reference equality of objects and gives the same answers. `Map` keys and `Reflect.compare`
   see the object. A value-interface box (struct in an interface) keeps its box object as the identity, as now.
2. **`Std.isOfType` and casts.** The test is on the object's class against the interface (`realtime_implements`, `IrTypeHashDispatch`): the object
   is what is tested today after unwrapping, so results do not change. A cast to an interface is a checked retype. Casting an interface value to a
   class is the existing class check. A *failed* cast must still throw the same catchable error.
3. **Conversions to and from Dynamic.** Today Dynamic holds the virtual, and `Reflect.field(view, name)` sees the *interface's* members. With the
   object, Dynamic sees all of the object's fields and methods. This is a visible difference for reflection on an interface-typed value. Haxe
   semantics on other targets expose everything, and `value-interface-reflection` (box classes) already tests the box case, so I propose to take the
   object's view, and to list the programs that depended on the narrower one (none in the corpus: the value-interface fixtures use boxes). Decision
   needed.
4. **Hot reload.** HashLink `cd615599a` keeps nominal virtual identities across module generations so a cached interface view survives an edit.
   Without virtuals for interfaces that machinery is not needed for them: the object is its own view. What replaces it is the *dispatch entry*: it
   changes when the set of implementors changes (a new class), so a live patch replaces the entry and callers keep calling it by name. Patch planning
   must treat the entry like any generated function (`Provider` kind, replaced when its row changes), and the interface type identity needed by
   `isOfType` stays in the type tables. The nominal metadata stays in use for the structural virtuals that remain.
5. **The native boundary.** Natives and FFI never receive interface views through the C ABI (projected records and primitives only). The runtime
   natives that touch virtuals (`native/runtime/reflection.c` unwraps a `HVIRTUAL`) keep handling them for structural types; with interfaces as
   objects they see fewer. The nativekit callbacks that take an interface-typed Haxe argument receive the object. To audit: each `HVIRTUAL` use in
   `native/runtime` (11 sites) for an interface assumption.
6. **Call cost.** Measured with a four-class benchmark now folded into `benchmarks/interface-dispatch/generate.py` (its `direct`, `today`,
   `virtual` and `linear` rows at 1 and 4 implementors; HashLink, best of 5 runs of 20M calls, machine load about 7.5 on 20 cores, so figures
   are preliminary; repeat on a quiet machine before relying on the third digit):

   | call | ns per call |
   |---|---|
   | direct class call (one class) | 0.8 |
   | **interface call today** (virtual adapter), 1 or 4 implementors | **22 to 24** |
   | class method table (hierarchy of 4) | 1.5 |
   | **class-id switch over 4 implementors** (the proposed dispatch, by hand) | **4.2** |

   The proposed form is about 5 times faster than today's virtual call at four implementors and is not slower for one. The cost grows with the
   number of implementors for a linear chain: for an interface with many implementors (UI components) the entry should use a jump table or
   binary search on the class id (`IrTypeHashDispatch` already emits the hash switch); measure at 8, 32 and 128 implementors before choosing the
   threshold. A per-class table in the runtime (an HL VM change) would be O(1) but is not proposed: HashLink changes go on `haxeon/main` only
   when necessary.

## Dispatch options, measured

`benchmarks/interface-dispatch/generate.py N out.hx` generates the benchmark for N implementors (1, 4, 32, 128). Each figure is the best of 3 runs of
10M calls over 1,024 objects of N classes, in ns per call; two full series agreed to within about 10%. The machine was loaded (load about 10 on 20
cores), so read the ratios, not the digits. HashLink, Haxeon plain build.

| implementors | today (virtual) | linear chain | `switch` | binary search | selector table, id in a field | selector table, id by class method |
|---|---|---|---|---|---|---|
| 1 | 23.5 to 24.3 | 2.4 | 2.4 | 2.4 | 3.3 | 3.7 to 4.1 |
| 4 | 22.6 to 23.8 | 4.6 | 4.1 | 4.7 | 3.9 to 4.0 | 4.5 |
| 32 | 23.4 to 23.6 | 11.3 to 11.7 | 7.8 to 8.0 | 6.0 | 4.0 to 4.2 | 4.5 |
| 128 | 26.6 to 27.1 | 39 to 41 | 21 | 7.3 | 4.7 to 4.8 | 5.1 to 5.8 |

- **Selector table** (dev-71's option c): one global function array; the call is `table[classId + selectorOffset(I.m)](receiver)`: an array
  get and a closure call, O(1) with no VM change. It is flat from 1 to 128 implementors. A `switch` on the id is not a jump table in the HL
  lowering today (it is 21 ns at 128, close to the linear chain half-way), and the binary search grows slowly (2.4 to 7.3).
- **Where the class id comes from.** A field costs 8 bytes per object (the same 8 bytes the removed interface cache field takes, per interface
  implemented; a net saving only for classes that implement two or more interfaces). Reading it through a class method (`cid()`, a method-table
  call, 1.5 ns) needs no per-object storage and costs about 0.5 to 1 ns over the field at every size. HashLink has no dense class id on `hl_type`
  to read, so the method is the choice that needs no VM change.
- **Decision (2026-12-07): the class id is on the type, in the VM.** The method was measured with every implementor extending one base class that
  declares `cid()`; real implementors share none, so on HashLink a method would need a compiler-made root class under every class, which reflection
  (`Type.getSuperClass`, class metadata) would have to hide, and which `String`, the other built-in classes and subclasses of extern classes cannot
  take, leaving them a second dispatch. Instead `hl_type` carries `class_id` (in the padding after `kind` on 64-bit, so its size and every offset the
  debugger reads stay as they are), the section format carries each object type's id, and `std.class_id(object)` reads it: two loads, inlined by
  the x86-64 JIT, a native call elsewhere. An interface value is then any object (`Dyn` in HashLink registers), with no root class and nothing
  visible to the language, and built-in classes get ids like the others.
- **Recommendation made first: the selector table with the class id read from the object's type.** It is at most about 1.5 ns slower than the
  best alternative at 1 to 4 implementors and the fastest or equal from 32 up, with no size threshold.
- **Decision when implementing (2026-12-07): a binary search on the class id in the dispatch entry, not a selector table.** The ids are in name
  order and stay so through a live session, so an interface's implementors are spread over the whole id range: a block per interface is the
  number of classes times 8 bytes for each interface method, and packing the rows (Dart's coloring) needs one table of mixed signatures, which
  only unchecked casts of closures can call, and which a live session must rebuild when a class is added. The binary search needs no table, no
  initialization and no closure: each arm is a typed direct call, the entry is an ordinary generated function that a live patch replaces like any
  other, and Wasm can take the same entry. Its cost grows with the logarithm of the implementors (2.4 to 7.3 ns from 1 to 128 above, against 23 to
  27 ns today). A packed table stays an option for an interface with many implementors if a profile asks for it; the entry hides which it is.
- **Small entries are spliced into their call sites** in a build that is not live; a live build keeps every entry one function, which a
  patch that adds a class replaces without touching its callers. An entry with at most four classes carries the inline hint
  (`IrInterfaceDispatch.SPLICED_TARGETS`), and nothing is ever inlined into an entry. A call site then holds the class test and a direct call of
  each method, as the old Wasm lowering did, and an engine that inlines (V8) decides about the method on its own terms. Two rules make this
  work. First, the inliner treats rows that came from a callee as that callee's final form, so it never inlines into them again. Second,
  HashLink declares `std.class_id` for any body that may hold a `ClassId`, not only while an entry function remains. With the methods merged
  into the call site instead, an interpreter benchmark on Wasm GC ran 13% slower than direct calls (110 against 97.5 ms): V8 then inlined less
  of the recursive evaluator around the call. Spliced with direct calls it runs at 99.5 ms. HashLink and the compiler's own speed are unchanged.

## Visible changes

- Reflection on an interface-typed value held as Dynamic shows the **object's** members, not only the interface's (`Reflect.fields`,
  `Reflect.field`, `Reflect.hasField`). It matches Haxe on other targets; keeping a narrower view would bring back an allocation and a second
  representation (decision of 2026-11-12). A corpus program pins it when the change lands: `Reflect.fields` of an interface-typed Dynamic lists the
  object's fields. (It cannot go into the corpus before, because it fails today.)
- Instances of classes that implement interfaces get smaller by the interface cache fields (8 bytes each).
- `Dynamic` casts to an interface type become a class check on the object. HashLink's runtime cast paths (`hl_dyn_cast*` to an `HVIRTUAL` of an
  interface type) must never be reached for interface types afterwards; if one is, it needs a typed replacement, not a fallback.

## How it fits the providers and the reachability walk

- The dispatch entry is a provider row `(Interface I, call m)` of kind `Provider`, found through `IrProviders` like the enum helpers. A
  `MethodCall` on a `Virtual` receiver is the typed operation that reaches the row; the walk then reaches the implementation of each *constructed*
  implementor (`IrConstructed`) through the entry, which is what it does for interface calls now.
- The entry's arms come from the walk's constructed set: an unconstructed implementor's arm is `Unreachable`. Today the entry would be generated
  from all implementors before the walk; generating it on demand from the walk's result is the 3b item "providers on demand" (`REACHABILITY_WALK.md`),
  and until then the arms of unconstructed classes are stubs (`Unreachable` bodies from the declaration-only slot), so nothing changes in what
  is kept.
- The class-table slots of an implementor keep their entries as declarations (the verifier resolves the call against the table), as now.
- Interface boxes of structs (`$value-interface-box:<Value>`) are created after the prune today; the entry for a boxed struct is generated with
  them. This is the second prerequisite already listed for on-demand helpers.

## Type tests through class ids

`x is C`, `x is I`, `Std.isOfType` with a type the program names, the checked casts (`IrCheckedDynamicCasts`) and `catch (e:C)` asked the
runtime: HashLink walks the super chain (`hl_safe_cast`) or scans the object's unnamed fields for the interface's cache
(`realtime_implements`), Wasm runs its reflective test (`__std_is_of_type`). Measured on HashLink (10M tests over 8 classes, a loop that
reads an array of Dynamic): 13.3-16.2 ns a test against 7.5 ns for the loop with a null check, and 7.5 ns for the loop reading the class
id.

What the `class-type-tests` stage (`IrClassTypeTests`) does, for a test whose type is a constant the program declares as a class (not a
value, not `String`) or an interface (not a value capability):

- **Class ids number the class tree in preorder** in a build that keeps no running objects (`IrClassIds.numberClasses`): roots and the
  subclasses of each class by name, a class no code creates taking no id. The classes under a class then have the ids after it. Still a
  function of the program, so a warm build equals a fresh one.
- **Each test calls a helper made per runtime test and type** (`$type-test:<test>:class:<C>`): the value's class id (`__object_class_id`),
  then a binary search over the ranges the type covers: a class's subclasses (one range), an interface's implementors (through a base or
  an extending interface), one class for an exact test.
- **A value with no id takes the runtime's test.** `__object_class_id` is -1 for null, numbers, strings, enums, closures and objects of a
  class the build numbered none for (made by reflection); the helper then calls the test it replaced. Every answer is the runtime's.
- **The id read is inline.** HashLink: `OGetType` and `OGetTID`, then the JIT-inlined `std.class_id` for an object, the runtime's
  `__object_class_id` for an interface value (it unwraps the virtual). Wasm32: null and the tag bit, then the type id in the classes'
  range. Wasm GC: `ref.test` of the object root, then the same range. HL/C: the same reads as C.
- **A live HashLink session keeps the runtime's test.** It hands a reloaded program the objects it kept, whose ids an earlier build gave:
  the same id can name another class there (`NominalInterfacePatchMain`). A Wasm patch keeps every live type's id
  (`WasmTypeIdPlan.compatibleWith`), so Wasm uses the helpers in every build. So does a test of a type value only known at run time.

Measured after (same loop): `is Base` 10.1 ns, an exact test 10.9 ns, an interface with 4 interleaved implementors 11.2 ns, an interface
nobody implements 9.7 ns. The self-compile runs about 0.06% more instructions for the stage.

Interface step 2 was not made unnecessary by this: compiled code in a build that is not live no longer read the interface cache fields,
but the runtime's test still did (live sessions, runtime type values, reflection), so removing them needed each class's interfaces in the
HashLink type metadata (implementation log 5).

## Plan

0. Done: the call-cost benchmark (HashLink), the dispatch options at 1, 4, 32 and 128 implementors (above). To repeat on a quiet machine.
1. Done for HashLink and the C backend (implementation log 2): `ToVirtual` from an object to its interface is a retype; an interface `MethodCall`
   becomes a call of the dispatch entry, a binary search on the class id; the entry is a provider of its interface, made again when its
   implementing classes, their ids or their methods change, warm and cold alike.
2. Done (implementation log 5): remove the interface cache fields (`interfaceSlotsFor`) and check the object sizes. Measured before doing it: a self-compile allocates
   0.95 MB less of 3.03 GB without them, the same peak and instructions; the UI saves 8 bytes per `View`. Removing them needs each class's
   interfaces in the HashLink type metadata (a bytecode version in the fork), since `realtime_implements` finds them through the fields. Type
   tests through class ids (a compiled test over the implementors' ids, as the entries do) leave only the reflective test with a runtime type
   value reading them, so this step waited for those.
3. Done (implementation log 3): Wasm calls the same entries. Gate: Wasm module sizes and the wasm-parity corpus do not get worse.
4. Done (implementation log 6). Tests: the reflection view (above), the native audit (the 11 `HVIRTUAL` sites in `native/runtime`), a warm-edit test that adds an implementor and
   must equal a cold build under `--check-reuse`, the live patch of an added implementor, and the `hl_dyn_cast*` check above.
5. Done (implementation log 6). Gate: `InterfaceMountRepro` allocates 0 bytes on HashLink, Wasm32 and Wasm GC; the driver passes in both prune modes; the live regression
   (a retained object and its interface view through edits and added implementors) passes.

## Open decisions

- Dense class ids: the compiler keeps the numbering (`IrClassIds`, the session's state) and writes each object type's id into its section; a
  class reloaded under a new generation keeps its id, as the patch's type carries the same one.
- **Live sessions keep the call by name (considered, not pursued).** The aim was one entry shape everywhere: ids that prove classes in a
  live HashLink build too, and no call by name. The call by name cannot go: a reload hands the new program objects the old module made,
  whose methods only the old module's code holds, so no arm of the new program can name their type and only a lookup by name reaches the
  method (`NominalInterfacePatchMain`); dropping it would drop reloads that keep objects. Ids that prove classes would not speed the entries
  either: a live leaf's exact test is HashLink's inline type compare, as cheap as the id compare. What they would bring is the class-id
  type tests in live builds (13 to 16 ns against 10 ns a test, development builds only), which needs ids a foreign object cannot collide
  with: a base per loaded module that every id read subtracts, a loader and ABI change for that gain. Revisit if live type tests show up
  in a profile.
- Whether an interface with many implementors (UI components) wants a packed selector table in its entry in place of the binary search; decide
  from a profile of the Materia app.

## Implementation log

1. **IR (this step, no behavior change).** `ClassId(output, object)`: an I32, verified (object or interface value in, I32 out), in the canonical
   codec and state equality, interpreted from `IrProgram.classIds`; no backend lowers it yet (they fail loudly). `IrClassIds` is the persistent
   assignment: a class keeps its id, new classes take the next ids in name order, a removed class's id is never reused, a cold build assigns by name
   order whatever the order the classes arrive in. How the warm = cold check accounts for a live session's ids: the state carries them, so the cold
   side of the check starts from the same `IrClassIdState` (the ids are an input, like the cached IR); a state-free cold build is compared with
   another cold build for determinism. `MethodCall` on a `Virtual` receiver stays the IR form of an interface call; the dispatch entry that lowers
   it is generated IR (`ClassId`, a table get, `CallClosure`), so no separate `InterfaceCall` instruction is needed. `ToVirtual` from an object to
   an interface stays an instruction and becomes a retype in the HashLink lowering (step 2).
2. **Dispatch through the class id on HashLink and C.** Three assembly stages after the typed interface dispatch (`IrPipeline.assembly`):
   `class-ids` gives the classes that can have an instance their ids: in a build that is not live the classes reached code creates (the
   dispatch walk's), so a loaded but unused module moves no id, plus the interface boxes of value types, numbered by name on every build
   (`IrClassIds.numberClasses`): no running object keeps an id there, so the ids are a function of the program and a warm build writes a
   fresh build's bytes without being given the session's ids; last build's numbering stays when the classes are the same. A live HashLink
   build, which a reload hands objects earlier builds made, numbers every class from the session's persistent ids, even though it walks
   from its entry: there an id is not a class's by the program alone (`IrClassIdState.ofProgram` is false). Only the entries read the ids, so a class a later pass adds has none (`-1` on HashLink). `interface-calls` turns each interface `MethodCall` into a
   call of its entry `$interface-call:I:m` (`IrInterfaceDispatch`), and `interface-dispatch` makes the entries the calls name: the receiver's
   `ClassId`, a binary search over the implementing classes in id order, and at each leaf a proof of the exact class, which lets the cast to
   it go unchecked (`IrExactTypeFacts`): where the ids are the program's, the compare of the id the search read with the leaf's (the verifier
   accepts it through its `CLASS_IDS` table), else a test of the exact class (`__object_has_exact_type`); and a direct call of the implementation, with the carrier conversions the typed
   entries make. HashLink keeps an interface value in a `Dyn` register: `ToVirtual` is a move, a cast to an interface (checked before it by
   `IrCheckedDynamicCasts`) is a move, and a type test names the interface's own type (`HlSymbolTable.interfaceType`); `std.class_id` is a
   native every program with an entry declares, so a live edit that gives an interface its second class adds no native and takes no reload.
   The C backend reads `->t->class_id` in place. **In a HashLink live session a receiver no arm takes is called by name** (`__interface_method`,
   then a closure call at the contract's type): a program loaded in place of another, with retained objects, is handed objects whose classes it
   has never seen, with ids from another session (`NominalInterfacePatchMain`); the exact test keeps such an object out of every arm even when
   its id collides with one, and the name finds its method as the virtual's lookup did. A receiver without the method throws, as before. Any
   other build has no such object, so its entries throw at once and carry no cast that a value's storage would have to cross. The interface cache fields stayed until step 2
   (implementation log 5): the runtime's `realtime_implements` read them.
3. **Wasm calls the same entries.** The `interface-calls` and `interface-dispatch` stages run for every target, and the Wasm backends lose their
   call-site dispatch (`WasmFunctionLower.virtualTargets` and the interface case of `MethodCall`). A class's Wasm type id is its class id after
   `WasmTypeIdPlan.CLASS_BASE`, the whole range kept for classes, so `ClassId` is the object's type id less one: a load on Wasm32, a
   `struct.get` of the root type on Wasm GC. The stable hash `__dynamic_object_type_id` gives back comes from a table by class id in static data
   (`WasmModule.classHashTable`), the collision chain only for the other types. The exact test is lowered inline (null, a tagged integer and a
   non-object are no class), `ExactCast` is a move on Wasm32 and a `ref.cast` on Wasm GC. A Wasm entry has no call by name: a Wasm patch keeps every
   live type's id (`WasmTypeIdPlan.compatibleWith`), so no receiver is another generation's object, and a receiver no arm takes is invalid.
   (At first the call by name stayed and trapped; its cast of the method to the contract's type failed IR verification when an argument
   was a closure over an inline enum.) The canonical IR codec carries the class ids
   (version 28), which a backend reads now. Across the interface programs of the parity corpus the modules are smaller: Wasm32 4.097 to 4.065
   MB, Wasm GC 2.134 to 2.131 MB.
4. **Class calls that carry a value take the same entries.** A method call on a class receiver whose signature carries a value type or an
   enum (`Nullable` of either included), where the classes under the receiver's class differ (no unique implementation), is a call of
   `$class-call:<len>:C:m`: the same search over the class ids of `C`'s subtree (`IrMethodResolution.subtreeOf`), each leaf calling its class's
   implementation directly, so a value the call carries never meets a method table or a Dynamic boundary. A nullable scalar argument or result
   takes the entry too (a value default's dispatch entry takes its argument as `Null<T>`): the nullable scalar flow specializes the entry like
   any function, so an explicit argument, an omitted one and an explicit null pass a flag and a payload to each override's own
   specialization. A live HashLink build keeps the method table for those calls, as its entries call a foreign object's method boxed. This replaces the typed class
   dispatchers (`IrTypedClassCalls`, deleted) and their separate stage. Every entry, interface or class, starts with the receiver check
   (`IrReceiverCheck`), which a backend drops where the receiver is proven non-null: `ClassId` assumes an object, and a null interface
   receiver used to crash in the entry. The live path passes the receiver to `__interface_method` as it is (an object is a `Dyn` argument
   without a conversion), so looking a method up by name lets no value escape to Dynamic.
5. **No interface cache fields (plan step 2).** A class's HashLink type lists the interfaces it implements that its base does not, closed
   over interface bases, as their virtual types (`HlTypeDef.Object.interfaces`, `hl_type_obj.implements`): HLB 11 writes the count after
   the binding count and the types after the bindings, as does section code version 3, which a patch's appended types carry too; HLB 10 and
   version 2 sections still load, without lists. The runtime's reflective test (`realtime_implements`) walks the type and its bases' lists,
   matching a virtual by its nominal identity so an object an earlier generation made still answers, and the unnamed cache field per interface
   is gone (`HlLower.implementedInterfaces`, the compiler identity state is HCS 13). An object loses 8 bytes per interface its class
   declares: 2M objects of a class with three interfaces peak at 65.0 MB of RSS against 122.5 MB.
6. **Tests and the allocation gate (plan steps 4 and 5).** `tests/programs/interface-view-allocations.hx` converts each instance to an
   interface for the first time, stores, calls, tests and casts it, and allocates nothing: on HashLink and the C backend by the collector's
   count, on Wasm32 and Wasm GC by the parity suite's census (`Mounts.perform`, inlining on and off). The warm-edit catalogue adds an
   implementor an unchanged module calls through, and has a base class take over an interface its subclass declares, in plain and live
   builds; the first found that a live build's `--check-reuse` built afresh without the session's class ids, so a class added late got
   another id and the dispatch entry ordered its arms differently (`checkLiveAfresh` now starts from the session's ids).
   `NominalInterfacePatchMain` calls through a function no edit changes, which reaches the class a patch adds only through the entry the
   patch replaces. The native audit: every `HVIRTUAL` site in `native/runtime` (`arrays.c`, `reflection.c`, `strings.c`) unwraps a
   virtual to the object it views; none assumes an interface. Haxeon makes no virtual value (`ToVirtual` lowers to `ToDyn`, a
   structure is its `$anon` record), and the VM makes one only for a register of a virtual type, which Haxeon never declares, so the
   unwraps were deleted; the one `HVIRTUAL` test left is of a type, the interface a type test names (`realtime_implements`).
