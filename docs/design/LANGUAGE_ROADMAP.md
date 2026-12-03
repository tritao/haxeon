# Language roadmap

Status: plan (2026-11-01, Haxe compatibility gaps added 2026-11-15). Collects the language and compiler features Haxeon has decided on or is considering, beyond
what the UI needs ([UI_LANGUAGE_FEATURES.md](UI_LANGUAGE_FEATURES.md)). Each feature gets its own design document, or a
section in an existing one, before it is implemented.

The rules for every entry:

- **Capabilities are declared through types.** A type opts into a capability by conformance (`implements Hashable`,
  `implements Observable`), not by metadata or by the compiler recognizing a library type. A conformance is declared
  when it changes what code means or commits the type to an API; a capability for diagnostics only, which every type has
  and which costs nothing where unused (`Debug`, [TEXT_FORMATTING.md](TEXT_FORMATTING.md)), is not. The compiler knows
  general mechanisms, never UI or other library concepts.
- **Narrow, typed, declarative.** Features are typed in place and work on every backend (HashLink, Wasm32, Wasm GC). No
  general-purpose macros and no aspect-style weaving.
- **No compatibility layers.** A feature that replaces an existing form ports every use in the same change and deletes
  the old form. Haxeon, its packages and their applications are maintained together.
- **No mechanism whose failure is silent.** A lifetime or cost property is declared and checked by the compiler, or
  its misuse is detected when it happens (an expired handle, a checked span). A leak, a dangling pointer or an
  allocation in a loop that must not allocate gives neither a compile error nor a failing test, so a mechanism that
  permits one unchecked needs an `unsafe` region. This matters more as more of the code is written by models, which
  correct what a compiler or a test reports and nothing else; for the same reason properties at function boundaries
  are declared rather than inferred.

## Decided

| Feature | Summary | Recorded in |
|---|---|---|
| Interfaces as the abstraction | No separate trait feature. Interface bounds dispatch statically and specialize for struct type arguments; a struct boxes only when converted to an interface-typed value. | [STRUCTS.md](STRUCTS.md) |
| Generic specialization for structs | Generic code over struct type arguments uses the concrete representation, the general fix for `Array<S>`, `Map<K, S>` and `T`-typed closures boxing structs. Extends [GENERIC_SPECIALIZATION.md](../internals/GENERIC_SPECIALIZATION.md). | [STRUCTS.md](STRUCTS.md) |
| `Equatable`, `Hashable` | Value-only declared equality, synthesized when every field supports it; nonconforming struct comparisons are errors. Class `==` is always identity, and interface `==` too unless the interface extends `Equatable`; classes cannot declare either capability. Replaces `@:structural`. | [STRUCTS.md](STRUCTS.md) |
| `Reference` | Bounds a type parameter to objects with identity: every class conforms without declaring it, an interface extending it admits only classes, and a struct, enum or abstract may not conform. `==` on a `T:Reference` is identity. Implemented. | [ADR 0013](../adr/0013-reference-bound.md) |
| Raw-value enums | `enum X:Int` and `enum X:String` give each case a code, with inline `rawValue` and checked `fromRaw()`; implicit conversions are rejected. Replaces `RawRepresentable` enum abstracts. Implemented. | [ENUM_MEMBERS.md](ENUM_MEMBERS.md#raw-value-enums) |
| `Flags` | Closed integer flags synthesize checked bit sets, immutable operations and readable formatting with no implicit conversions. Implemented. | [STRUCTS.md](STRUCTS.md#closed-flags) |
| `Diffable` | Explicit conformance for field masks (`Diff.mask/apply/bit/all`); writes only to writable fields. | [STRUCTS.md](STRUCTS.md) |
| Key paths | Typed field references, readable/writable capabilities, composition and `Diff.bit` paths. Escaped nullable-struct values await scalar callable ABI support. | [KEY_PATHS.md](../reference/KEY_PATHS.md) |
| Signals core | `Signal<T>`, `Derived<T>` and `Effect`, with push invalidation, pull recomputation and per-frame batching. | [ADR 0002](../adr/0002-reactive-ui-model.md) |
| `Observable` | Classes whose fields are tracked individually by the compiler; replaces per-field signals and revision counters. | [ADR 0002](../adr/0002-reactive-ui-model.md) |
| Result builders | Conditional proposal: a library-declared builder lowers `if`, `switch` and `for`; stage 3 did not require it. | [UI_LANGUAGE_FEATURES.md](UI_LANGUAGE_FEATURES.md) |
| Lazy parameters | Conditional proposal: `Lazy<T>` parameters receive the caller's expression unevaluated; stage 3 did not require it. | [UI_LANGUAGE_FEATURES.md](UI_LANGUAGE_FEATURES.md) |
| `internal` | An access level for what a package's modules share but its users may not use, enforced per manifest package, with named friends (`package.friends`) for its own test projects and no public declaration exposing an internal type. Implemented. | [LANGUAGE_SUPPORT.md](../reference/LANGUAGE_SUPPORT.md) |
| Enum members and per-case constants | `enum` is the one construct for closed value sets: any methods and static members, and immutable per-case constants (`final` fields each case sets, checked complete at the declaration). Raw codes are raw-value enums. Implemented. | [ENUM_MEMBERS.md](ENUM_MEMBERS.md) |
| Errors as values | `Result<T, E>` in the prelude for expected failures, must-use values (`MustUse`, `_ = expr;`), prefix `try` propagation with the same error type, and `Void` as the unit type. Exceptions stay for bugs. | [ERROR_MODEL.md](ERROR_MODEL.md) |
| Borrowed struct parameters | Not needed: passing a struct down calls allocates nothing on HashLink (measured; `struct-argument-passing.hx` keeps it so), so a struct `LayoutStyle` is not blocked on borrows. | [STRUCTS.md](STRUCTS.md#passing-structs-borrowed-parameters-not-needed) |
| Equality through an interface | Values of an interface that extends `Equatable` are equal when they have one dynamic type and its `==` holds, so UI descriptions compare without a hand-written check. Implemented: `==` on such an interface, and a struct field or array element of one in synthesized equality, compares through the boxed values' dynamic equality; none hashes. | [ARCHITECTURE_NOTES.md](../../packages/ui/docs/ARCHITECTURE_NOTES.md#beyond-the-end-state-descriptions-as-values) |
| Named arguments and memberwise initializers | Calls may name arguments in declaration order, skipping optional ones, and structs get a synthesized memberwise initializer and `with`. An extension: every Haxe call keeps its meaning. Implemented. | [NAMED_ARGUMENTS.md](NAMED_ARGUMENTS.md) |

### Raw-value enums (implemented)

`enum X:Int` and `enum X:String` synthesize inline `rawValue` and checked static
`fromRaw(value):Null<X>` from their cases. Unknown codes return null; there are no
implicit conversions. The nominal type survives checking while storage keeps the
code's representation. See [ENUM_MEMBERS.md](ENUM_MEMBERS.md#raw-value-enums).

### Key paths (implemented)

`\Node.width` and chained paths resolve stored fields at the expression site.
`WritableKeyPath<R,V>` grants checked writes through root places; `KeyPath<R,V>`
is readable. Composition, declaration-based equality/hash, display, Observable
tracking and `Diff.bit(\Type.field)` are implemented. The field-name `Diff.bit`
form is removed. Known paths and generic constant path arguments lower to field
operations independently of inlining. Escaped scalar-valued paths pass zero-object
censuses on HashLink, Wasm32 and Wasm GC, including composed nested-struct roots.

Escaped `Null<Struct>` values still box across typed callable boundaries. This
general closure/generic-call ABI gap is assigned to queue item **a2: inline
`Null<T>` through the callable ABI**.
The recorded failing allocation expectation stays in KEY_PATHS.md until a2
passes it.
Nested tracked-struct writes remain explicit `E1027` errors. Bindings, optional
traversal, reflection by name and general `inout` are excluded.
See [KEY_PATHS.md](../reference/KEY_PATHS.md) for the specification and measured blocker.

## Considered

Drawn mostly from Swift, filtered for Haxeon's goals: value types without allocation, typed native interop, and explicit
capabilities.

### Generated UI-to-native enum mappings (NativeMapped by case name)

Consider generating exhaustive mappings between plain UI enums and closed native
binding enums from case names, with an explicit renaming table where necessary.
Revisit once roughly 15–20 hand-written mappings justify it; native integer
ownership stays in the generated binding, and UI tags remain independent.

### Inline enums with payloads

Enums with payloads can allocate one object per value. An inline enum stores its tag and largest
payload inline, as `Null<S>` stores its presence flag; `Null<S>` is the one-case version. It reuses struct flattening and
scalar flow, and belongs with flat structs ([STRUCTS.md](STRUCTS.md) stages 2–3). UI conversions cover sizing modes
and effects; `Paint` remains a native resource with identity and lifetime. Enums have no identity, including when boxed; payload enums require declared `Equatable` or `Hashable` for
`==`/`!=`, while nullary enums have tag equality. The full rule, including `Type.enumEq`, is in
[STRUCTS.md](STRUCTS.md#enum-value-semantics-and-inline-layout). Declared equality is implemented. Source inline storage starts with the closed non-generic subset documented there;
the remaining escape, native-layout and generic transport blockers are listed explicitly. Spare-bit (niche) encoding
may later store a presence flag or tag within a payload, shrinking forms such as `Null<Bool>` and small enums in structs;
consider it with a2's inline `Null<T>`.

### Resource cleanup

Deterministic release is layered by need rather than solved with one mechanism:

1. **Scoped cleanup (implemented).** `defer` runs a statement at block exit, and `scoped var` disposes a value whose
   type implements `Disposable`. Cleanup runs on normal and exceptional exits in reverse registration order, with the
   first exception preserved; nullable values are skipped. The compiler rejects direct escapes and reassignment. The
   syntax, typing and target lowering are in [SCOPED_CLEANUP.md](../reference/SCOPED_CLEANUP.md).
   Next: a lint for a `Disposable` local that is neither `scoped`, disposed, returned, stored nor passed on. Most
   release today is a manual `dispose()` call, and the lint finds the missed ones without a type-system change.
2. **Owner scopes.** UI-held resources (GPU textures and buffers, subscriptions) register cleanup with their reactive
   scope and are released on unmount ([ADR 0002](../adr/0002-reactive-ui-model.md) decision 2). No language feature.
3. **Move-only types,** below, only where a mistake corrupts memory rather than leaks: native memory and GPU handles
   passed between owners.

Finalizers are not used for resources: their timing is nondeterministic.

### Move-only types and parameter ownership

Deferred until layers 1 and 2 above leave real bugs in practice.

Structs that cannot be copied, only moved, with cleanup that runs when their owner ends (Swift `~Copyable` with
`borrowing`/`consuming` parameters; Rust ownership). They suit native resources (GPU buffers and textures, native-memory
spans, file handles), which today are GC classes with manual release, where a double free or a missed release is found
only at run time. They also give `NativeSpan<T>` and `RawPtr` explicit lifetimes. Belongs with
[NATIVE_MEMORY.md](../reference/NATIVE_MEMORY.md) and `STRUCTS.md` stage 3.

Open (2026-12-01): robotics device handles and the realtime contexts below are a second reason to take this up, apart
from bugs in practice. The deferral stands until that is decided.

If taken up, the form is narrow, and a prototype on `FileHandle` and the GPU `Buffer` comes before an ADR. A design
reviewed in December 2026 (`interface Unique extends Disposable`, a `consume` parameter modifier, container storage as
unique buffers, generics later) was not adopted:

- **Not an interface.** Every compiler-known marker interface adds a capability; uniqueness removes one, so an upcast
  to `Disposable` or any other interface the type implements would copy the value. Subclasses would inherit the marker,
  and `dispose()` would be callable through a borrow.
- **Structs, declared with a modifier:** no inheritance, identity or interface conversion; a deinitializer only the
  compiler calls, and consuming methods for release that can fail (`close():Result`).
- **Generics are not a later step.** `Null<T>`, enum payloads (`Result<FileHandle, FileError>`) and `Array` elements
  must take unique values from the start, with rules for pattern bindings and indexed access.
- **A flow-sensitive move checker,** built on `FlowFacts` rather than the flow-insensitive closure-escape check, with
  an all-paths move rule instead of drop flags, and an exclusivity rule for borrows of fields.
- **Few candidates.** Most `Disposable` types are shared by design (audio voices in several lists, GPU resources in the
  renderer's registry, UI resources in reactive scopes). If the prototypes need shared ownership too, generational
  handles in owner tables are the answer, not move-only types.
- **Not a route to the collector-free subset:** unique objects in the collected heap do not advance it.

### `inout` parameters

Passing a struct place to a function that edits it in place, with `&` written at the call site and exclusive access
checked. [SCOPED_PLACES.md](SCOPED_PLACES.md) defers `ref` parameters for lack of a consumer; record-editing helpers in a
flat node store (ADR 0002 decision 4) would be one. Decide with that prototype.

### Typed storage for the standard collections

The specialized generic `Map` and inline struct arrays store values in their concrete representation, but the standard
reference maps (`IntMap`, `StringMap`, `ObjectMap`) still keep native values in `Dynamic` boxes, and arrays of nullable
elements go through the dynamic array ABI. Each needs a checked conversion where the boxed view meets typed code (for
example when iterating the values of a nested map, or after `copy`/`slice` of a nullable-element array). Give these
collections the same specialized, typed storage so the values are never boxed, then delete those boundary conversions in
the same change. Belongs with the flat structs and generic specialization work.

The same change covers scalars. Generic code specializes for scalar type arguments (`Int`, `Float`, `Bool`, `Int64`)
as it does for structs and raw pointers, so `Array<Int64>` or `Signal<Int64>` does not box each value. `Null<T>` of a
scalar uses the inline presence-flag layout of `Null<S>` rather than a boxed primitive. `Int64` arithmetic lowers to
native 64-bit instructions on HashLink rather than runtime calls.

### Borrowed native views of struct arrays

An `Array<S>` of Flat structs already stores its elements in C layout. A scoped borrow (`scoped var span =
rects.borrowSpan();`) lends that storage to native code as a `NativeSpan<S>` for the scope: without a copy on HashLink
and Wasm32, and through one copy into linear memory (and back, for a writable borrow) on Wasm GC, whose arrays native
code cannot address. Operations that can reallocate or reorder the array are rejected while it is borrowed. Only Flat
element types qualify. Data that native code or the GPU reads every frame, or large data, is allocated in native memory
from the start instead; that is the default for frame data. The borrow is implemented with the node-store prototype
(ADR 0002 stage 2) only when a concrete caller needs it.

### Byte views with explicit byte order

`haxe.io.Bytes` stays exactly as Haxe has it (compatibility), but it is a weak design: signedness and width are not in
the names (`get` is unsigned, `getUInt16` has no signed twin, `getInt32` no unsigned one), every multi-byte accessor is
little-endian with no big-endian form, `sub` copies, and what an out-of-range access does differs by method and target.
Newer platforms converged on one shape:

| | View without a copy | Byte order | Out of range | Typed record at an offset |
|---|---|---|---|---|
| C# | `Span<byte>` over `byte[]` or native memory | `BinaryPrimitives.ReadUInt16BigEndian` | always throws | `MemoryMarshal.Read<T>` |
| Dart | `ByteData`/`Uint8List` views of a buffer | `getUint16(offset, Endian.little)` | always throws | no |
| Go | slices (`b[i:j]`) | `binary.BigEndian.Uint16(b)` | always panics | `encoding/binary.Read`, `unsafe` |
| Swift | `Span`/`RawSpan`, `Data` slices | `UInt16(bigEndian:)` | always traps | `load(fromByteOffset:as:)` |
| Haxe | none (`sub` copies) | little-endian only | per method and target | no |

A Haxeon byte view would follow it, closest to C#'s since `NativeSpan<T>` already has the model: an owner (`Bytes`) and
a view (bytes, offset, length) made without a copy; accessors that name signedness, width and byte order
(`readU16be`, `readI32le`, `writeF64le`); one catchable out-of-range error on every target; and reads and writes of a
`T:Flat` record at an offset. It is built when a concrete caller needs it (the compiler's HashLink writer, binary
format packages, networking), not ahead of one.

### Optional flat values in native layout

`Null<S>` is not Flat today, so an optional value cannot appear in an FFI record, `RawPtr`/`NativeSpan` memory or a
native node-store record; code must spell an explicit presence field and convert at the boundary. Decided: when `S` is
Flat, `Null<S>` is Flat, with a defined C layout `{ uint8_t present; padding to S's alignment; S value; }` whose payload
is zeroed when absent, so records compare byte for byte. It is Portable when `S` is. Generated C headers emit one named
optional type per use (for example `hx_optional_rect`). Wasm GC keeps its flattened managed form; the C layout applies
wherever bytes are exposed. Implement with native memory and the node-store prototype (ADR 0002 stage 2), with
cross-target layout tests, and record it in STRUCTS.md "Flat and Portable".

### Allocation-free iterator chains

`filter`, `map`, `fold`, `sum`, `any`, `count` and similar adapters over arrays, struct arrays and ranges lower to a
single loop with no closure, iterator or intermediate array allocation, specialized like other generic code. The
existing `Lambda`/array helpers that allocate per step are ported to the same API and deleted (no parallel forms).
Measured by the usual zero-allocation censuses on all targets. A strong fit for per-frame UI code.

### Explicit `unsafe` regions for raw memory

`RawPtr` arithmetic, unchecked `NativeSpan` access and other operations whose misuse corrupts memory are allowed only
inside an `unsafe { ... }` block (or an `unsafe` function), so dangerous code is visible and searchable. Checked
`NativeSpan` access stays safe. Relevant now that native memory is the default for frame data.

### Checked "no managed allocation" functions

A function declared not to allocate from the collector, verified transitively: no object, array, closure or box
allocation, no value becoming `Dynamic`, and no call to a function without the declaration. The IR already records
every allocation site and every boxing row, so the check is a pass over existing data, and its diagnostic names the
call chain down to the allocation. It turns "this frame or control loop must not allocate" from a census run after
the fact into a compile error. First step toward the two entries below, and useful without them.

### Realtime contexts

A stricter declaration for robotics control loops: the code touches no collector memory at all, only scalars, flat
structs, owned storage, handles and move-only resources, and talks to collected code through queues of flat messages
or moved buffers. A thread that runs only such code need not stop for a collection, which "no allocation" alone does
not give, since a collection started by another thread stops every thread that can touch the heap. Needs the check
above and owned storage; whether the runtime can leave such a thread running during a collection is not yet verified.

### Generational handles over owned tables

The recommended shape for entities, scene and UI nodes, component stores, device registries and compile-server
records: one owner (a world, a session) holds the storage, and everything else holds a handle of a slot and a
generation. Resolving a handle is a checked lookup that reports an entry that was removed or replaced. A handle does
not keep its target alive, so cycles are not a memory question, and it can be serialized, sent between threads and
kept across a hot reload. A library type over flat struct storage, with no language feature beyond what structs and
generic specialization provide; works unchanged on Wasm GC.

### A collector-free subset

The entries above, with move-only types, `inout` and borrowed views, add up to a subset that needs neither tracing nor
reference counting: owned containers and strings, borrows that can be parameters or locals but are never stored,
captured by an escaping closure or returned, closures that do not escape or that own their captures, generics
specialized per type, and `Result` in place of `throw`. It is a property checked per function inside the collected
language, not a dialect or a compiler mode. At the boundary: collected code may call it and lend or move owned values
in; it may not call collected code; owned storage holds a collector reference only through a rooted handle; a
collected object that holds an owned value releases it by explicit disposal. On Wasm GC owners are engine objects and
the compiler still runs their cleanup at scope end, so behaviour does not differ by target. Its cost is a second set
of containers and strings beside `Array`, `Map` and `String`; algorithms written over spans limit the duplication.
Not planned as a whole. Each part is taken up on its own need, in the order: the allocation check, move-only types,
borrows and spans, owned containers and realtime contexts.

### Interface extensions: retroactive conformance and static members

Haxeon keeps interfaces as its only abstraction (no separate trait system) and extends them only where a consumer needs
it:

- **Conformance extensions:** `extension Rect implements Hashable { ... }` makes an existing type conform outside its
  declaration. Allowed only in the package that declares the type or the one that declares the interface (an orphan
  rule), so conformances cannot conflict. Needed when a bindings or stdlib value type must be a map key or `Codable`.
- **Static interface members and `Self`:** an interface may require static functions, and may name the conforming type
  as `Self` (`static function decode(r:Reader):Self`). Decoding needs this because no value exists yet to call an
  instance method on (`function load<T:Decodable>(r:Reader):T return T.decode(r);`). In specialized generic code `T` is
  concrete and `T.decode(r)` is a direct static call with no boxing; in erased code the call goes through the type's
  runtime descriptor (the same per-type metadata as the constant-time class tables). Same route as Swift required
  initializers, Rust associated functions and C# 11 `static abstract` members. Also enables default values
  (`static function defaultValue():Self`) and generic math (`T.zero()`, `T.add(a, b)`). Rejected alternatives: passing
  decoder objects at every call site (unchecked, verbose), decode-into-a-default-value (needs a static default anyway,
  fails for immutable structs and enums), and compiler special cases for `Codable` (violates the general-mechanisms
  rule). Implement when `Codable` is picked up, on all three backends with the usual tests.

Default interface methods stay on demand; associated types and blanket implementations are not planned unless the
iterator work requires them.

### Width subtyping for anonymous structures (Haxe compatibility)

Haxe lets a value of `{a, b, c}` be used where `{a, b}` is expected (only an object literal with extra fields is an
error). Haxeon accepts only the same field set (`TypeRelations.anonymousReadOnlyWidening`), because each structure shape
has a fixed layout. It is a common Haxe idiom (options records, passing a richer record to code that reads two fields),
so ordinary Haxe code fails here, and code that must build with both compilers has to stay within the stricter rule:
the compiler's own sources broke self-hosting this way when two copies of one rules type drifted (now one declaration,
`SwitchTypingRules`).

Supporting it needs a view of the wider object through the narrower type, not a copy: structures are reference types,
so `==` and writes through the view must reach the original. HashLink has virtual objects (`ToVirtual` is already in
the IR); Wasm32 and Wasm GC would need field-index tables like the typed interface tables. A value whose shape matches
exactly keeps the fixed-layout path, so only the widening conversion pays. Needs a design document before it is
implemented.

### Class and enum values: `Class<T>` and `Enum<T>` (Haxe compatibility)

Haxe lets a class or enum be a value: `trace(Button)` prints it, `var type:Class<Dynamic> = Button` holds it, and the
reflective `Type` API takes one held that way (`Type.getClass`, `getSuperClass`, `resolveClass`, `typeof`), as does
`haxe.EnumTools` on an enum itself (`Color.getName()`, `Color.createAll()`) and a static extension whose first argument
is `Class<T>`. Haxeon supports these only on a class or enum named where they are called (`Type.getClassName(Button)`,
`Type.createInstance(Button, [])`), resolved while typing. A class used as a value anywhere else is `E1016` ("A class
used as a value (Class<Button>) is not supported yet"), reported by the typer where the value is converted
(`ConversionResolver.convert`). Until then the typer gives a class reference the instance's type, which is what lets it
reach a conversion at all.

Supporting it needs a runtime value per class and enum, and a type for it in the typer:

- **Typing:** a class reference gets its own type, `Class<T>` (and `Enum<T>`), instead of the instance's, so a value
  use is typed rather than detected; the static-member receivers keep using the reference itself.
- **HashLink:** classes already have runtime type objects (`$Button` is what Haxe's HashLink target prints), so a class
  value can be the type's global, and the reflective calls read it.
- **Wasm32 and Wasm GC:** no class objects exist; each class and enum named as a value needs a descriptor (its name,
  its base, its constructor and its fields, as the reflection tables already hold for `Type.getInstanceFields`), emitted
  only for the classes a program uses as values.
- **Reachability:** a class used as a value keeps its constructor and the members reflection can reach, as
  `Type.createInstance` already does for a named class.

Needs a design document before it is implemented. Until it lands, code that holds classes as values uses an explicit
factory (`() -> new Button()`) or a name (`Type.getClassName`).

### Other Haxe compatibility gaps

[LANGUAGE_SUPPORT.md](../reference/LANGUAGE_SUPPORT.md#not-yet-supported) lists ordinary Haxe that Haxeon rejects. By reach:
`using` static extensions first (parsed, then resolved as a static call during typing, so no backend changes), then
indexing `Dynamic` values (JSON), structure and extractor patterns, rest parameters, and the missing standard library
types and functions. Each is plain Haxe semantics, so it needs a test per backend, not a design document.

Haxeon stays stricter than Haxe only where Haxe's code would fail when it runs (null-safe references), and follows
Haxe where it has defined behaviour. Three follow-ups apply that rule. Two are done: code after a `try` that always returns is the warning `W1007`, and
`W1001` (a nullable scalar read as its default) is silenced per project or declaration (`warnings`, `@:noWarning`). An
identity-keyed map stands in for Haxe's `ObjectMap`, beside the `Hashable` maps, still to come; it needs a short design
note for its key rules and runtime storage.

### Smaller conveniences

Check each against what Haxeon already supports before designing it.

- **`if let` / `guard let`:** unwrap an optional, including `Null<S>`, and narrow in one step.
- **Default interface methods:** static extensions would cover most uses once `using` is supported; add on demand.
- **`Codable`** (= `Encodable` + `Decodable`): format-independent field encoding for value types, synthesized when every
  field conforms; `Encodable`/`Decodable` alone for one-way data. Not object-graph serialization (objects have identity;
  graphs stay explicit), and distinct from Haxe's `haxe.Serializer` format. Replaces the MessagePack attributes and the
  metadata-driven codec requests; requires static interface members (decode) and uses conformance extensions for types
  declared elsewhere.

### Not planned

- **Property wrappers** (`@State`, `@Published`): `Observable` covers them, and they are macro-like.
- **General macros:** contrary to the rules above.
- **Opaque result types** (`some View`) and builders that produce nested static types: they serve SwiftUI's static
  diffing; Haxeon's views are runtime trees.
- **Aspect-oriented weaving:** behaviour applied from elsewhere by pattern matching is non-local, fragile under renames
  and hard to optimize. Cross-cutting concerns use declared mechanisms (`Observable`, `Diffable`, the profiler pass,
  verify mode).
- **Actors and structured concurrency:** revisit if simulation work becomes multithreaded.
- **Reference counting** (Swift ARC) instead of the tracing GC: cycles leak without manual `weak` links, every pointer
  copy costs a retain/release unless a large ownership optimizer removes it, releases must run when an exception
  unwinds, every native needs an ownership convention, and Wasm GC uses the host's tracing collector. Deterministic
  cleanup comes from the resource layers above; GC cost is addressed by allocation-free values and by the collector
  itself, see [COLLECTOR_PLAN.md](COLLECTOR_PLAN.md) (proposal). That plan may end in counts kept by the runtime for
  references stored in the heap only, which no source code can observe; it is not this feature.

## Order

1. `Equatable`, `Hashable` and `Diffable`, replacing the former structural metadata; key paths specified alongside.
2. Signals core (ADR 0002 stage 1).
3. `Observable` (ADR 0002 stage 1b).
4. Result builders and lazy parameters are deferred. ADR 0002 stage 3 selected plain Haxe structural scopes and a
   minimal explicit text binding; revisit these features only if later measurements establish a need.
5. Flat structs, arrays of structs and generic specialization for structs, with inline enums. Struct arrays and
   struct-specialized generic storage are implemented across HashLink, Wasm32 and Wasm GC; payload enums use declared
   value equality. The closed source subset uses inline lanes; wider enum transport and the UI conversion remain in progress. See [STRUCTS.md](STRUCTS.md) and
   [GENERIC_SPECIALIZATION.md](../internals/GENERIC_SPECIALIZATION.md) for the layouts and measurements.
6. Key paths are implemented before UI bindings: typed stored-field references, checked writes, composition,
   equality/hash and the `Diff.bit` port.
7. Inline `Null<T>` through the callable ABI (queue **a2**): carry presence and payload through closures and generic
   calls, including escaped key paths, and make their recorded nullable-struct census zero.
8. Typed storage for the standard reference maps and nullable-element arrays, deleting their boxed boundary
   conversions; generic specialization and inline `Null<T>` for scalars, and native `Int64` operations.
9. Scoped cleanup (`defer`, `Disposable` scoped bindings) is implemented.
10. `inout` with the node store prototype; move-only types for native memory only if scoped cleanup and owner scopes
   leave real bugs.
11. Errors as values, in the stages of [ERROR_MODEL.md](ERROR_MODEL.md#stages): generic enum methods, `Result`,
   must-use, `Void` as the unit type, `try`, then the boundary packages' migration.
12. Descriptions as values for the UI: equality through an interface (done), then `LayoutStyle` as a struct (borrowed
    parameters turned out not to be needed)
    ([ARCHITECTURE_NOTES.md](../../packages/ui/docs/ARCHITECTURE_NOTES.md#beyond-the-end-state-descriptions-as-values)).
13. Smaller conveniences when a concrete use appears, such as abstract classes (Haxe 4.2's `abstract class`), which
    no hierarchy needs yet.
