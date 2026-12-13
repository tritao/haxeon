# Type values: classes and enums as runtime values (design note)

Status: reviewed by haxeon-e4 (2026-11-19, folded in below); phases 1, 2 and 3 have landed (phase 3: "As built" below).
Phase 1 (`Type.enumConstructor`, `Type.enumParameters`, Haxe's `EnumValueTools`) has landed, and so have `Type.createEnum`,
`Type.createEnumIndex` and `Type.allEnums` on a named enum (5b77054c4), none of which needs runtime type information.
Phase 2's slices 1 to 3 have landed: a class, interface, enum or `String` named as a value is its descriptor
(`Class<T>`, `Enum<T>`), and `getClassName`, `getEnumName`, `getSuperClass`, `getInstanceFields`, `getClassFields`,
`getEnumConstructs`, `getClass`, `getEnum` and `typeof` (with `ValueType`) are ordinary code in `stdlib/Type.hx`.
`createInstance` with an array literal and `createEmptyInstance` are folded on a class named where they are called
(`TypeReflection`), and run on a class held as a value since phase 3, which also brought `resolveClass` and `resolveEnum`. `enumIndex`, `enumConstructor` and
`enumParameters` on `Dynamic` are ordinary code over `runtime.EnumOf`, whose natives the compiler makes per program beside
`__type_enum_of`: an exact test against each enum (specializations first), then the case index, or a call of the enum's
argument reader. The reader is typed from the same code as the static `enumParameters` (`EnumReflection.parameters`), so
both answer alike; it is asked for with the enum's reflective equality, by the code that puts its values in `Dynamic`, as a
gate on "some code reads arguments dynamically" would leave warm builds unlike fresh ones. A program whose code never
reads them has the readers left out at assembly. `EnumValue` is a type a value has (below, "As built"): every enum value
converts to it and every enum satisfies `T:EnumValue` without declaring it, and nothing else does. `haxe.EnumValueTools` is
ordinary stdlib code over it (generic inline functions calling `runtime.EnumOf`, whose functions the typer reads as it reads `Type`'s), so a specialization at a known enum reads the case where it is; in a body
typed once, `Type.enum*` on a type parameter's value is a parameter operation (`EnumReflection`) the elaboration pass writes
out at the representation. Being ordinary generic calls, they need the enum's type arguments when they are typed, as every
generic call does. `haxe.EnumTools` gives `getName` and `getConstructors` on `Enum<T>`, and a type's name takes the `using`
extensions of its type value once its statics miss (`Color.getName()`), as in Haxe. `Type.createEnum`, `createEnumIndex` and
`allEnums` on an enum held as a value, and `haxe.EnumTools`' `createByName`, `createByIndex` and `createAll`, are ordinary
code in `stdlib/runtime/EnumOf.hx`, which `Type` and `haxe.EnumTools` call, over the enum's creator (below). The decisions are taken (end of the note).

### As built

- A descriptor is a static field per declaration (`IrTypeDescriptors`), not yet a provider row: `TypeDescriptor(T)`
  lowers to a read of it on every backend, and one boot function, run before any static initializer, makes the
  descriptors the program's functions read, with the bases of their classes. Its contents come from the declaration
  (`TypeDescriptorContents`), so a warm build makes the descriptor a cold one does. Each list is one constant string,
  split when a program asks, so a descriptor costs one object at boot.
- A descriptor keeps its own instance fields; `instanceFields()` appends its bases'.
- Any `Class<T>` (`Enum<T>`) is a `Class<Dynamic>` (`Enum<Dynamic>`): the type argument is the typer's alone, and two class
  values compare whatever their type arguments.
- `getClass` (slice 3) is ordinary code over `runtime.ClassOf.classOf`, whose native (`__type_class_of`) the compiler
  makes per program that calls it (`IrTypeDescriptors.ofValues`; loading `runtime.ClassOf` alone makes nothing,
  `withoutUncalled`).
  It reads the object's stable type hash (`__dynamic_object_type_id`), finds it by binary search (`IrTypeHashDispatch`),
  and confirms the class with an exact type test, since hashes may collide (option 2d below).
  - A class of the `runtime` package (a structure on Wasm, a class value) is a representation, never a value's class.
  - A value class's value has no identity, so it has no class: `getClass` is null and `typeof` is `TObject`.
  - On HashLink, an object made before a live patch replaced its class has the old `hl_type`, which no exact test of the
    patched program matches: `getClass` of it is null.
- `getEnum` reads the same way through `runtime.EnumOf.enumOf` and `__type_enum_of`, whose function tests the value
  against each enum in turn, the `EnumDescriptorOf` chain of section 2: the enum Dynamic dispatch lowers each test.
  `typeof` tests the value's kind first, then its enum, then its class, and is `TObject` for anything else.
- **Runtime types** (`RuntimeTypes`): a type test names, and a value is, one of a class, an interface, an enum, `Int`
  (`Int32`), `Float` (`Float64`), `Bool`, `String`, `Array`, `Int64`, `Bytes`, or a number of a width (`Int8`,
  `UInt8`, `Int16`, `UInt16`, `UInt32`, `UInt64`, `Float32`), each boxed at its width (ADR 0024 decision 5); a typedef
  names what it stands for. Every other name is rejected with its reason, in one diagnostic (E1016): an abstract, a
  structure type, a function type, a C type. A number test passes every number whose type widens to the tested one
  without loss: an `Int16` is an `Int`, a `Float` and an `Int64`, an `Int` an `Int64`, a `UInt32` an `Int64`, a
  `UInt64` and no `Int`, a `UInt64` nothing else, a `Float32` a `Float`. It does not narrow a `Dynamic`, as narrowing would convert the value to the tested type.
- **A test against a held type** (`Std.isOfType(value, type)`, `isExactType`, `downcast`, with `type` a `Class<T>` or
  `Enum<T>` value) calls `runtime.TypeTest`, which `Std` brings as a companion module. Its native (`__type_is_instance`)
  is made per program after the descriptors are known: it compares the held descriptor with each type the program has
  as a value, the only ones a variable can hold, so they are few, and the one it is runs the test IR generation emits
  for `value is T` (`IrGenerator.typeTest`).
  So a held test answers what the static test answers, value classes, generics and enums included, and adds no
  descriptor. A type named where it is written (`Std.isOfType(value, Child)`) is the static test, narrowing included.
  `tests/programs/type-test-held.hx` runs every static test there also through a held type.
- The two natives are in two modules, so a program that only asks for enums makes no class search and no descriptor of
  every class, and a program that asks for neither has none of it.
- **Making a value of a held enum** (`Type.createEnumIndex(e, index, params)`, `createEnum`, `allEnums`, with `e` an
  `Enum<T>`) runs `runtime.EnumOf`'s functions of those names (which `haxe.EnumTools` calls too, so it loads no more than
  that module). `Type` declares its three as intrinsics, without a body (`StdlibNames`): the typer writes a call out on an
  enum named where it is written (`EnumCreation`), and checks one on a held enum against `Type`'s declaration, so its errors
  name `Type`'s function, and makes it a call of `runtime.EnumOf`'s, which has the same signature
  (`CallResolver.typeIntrinsicCallAs`). A call on an enum named so reaches no body that makes held values. They call `runtime.EnumOf.create`, whose native (`__type_enum_create`) is made per program that calls
  it, after the descriptors are known, as the held test's is: it compares the held descriptor with each enum descriptor the
  program has and calls that enum's **creator**, `(index, arguments) -> Dynamic`. The creator is typed from the same syntax
  as the calls on an enum named where they are written (`EnumCreation`), so both make the same values and throw the same
  errors; it gives null for a case with arguments given none, which `allEnums` skips and `createEnumIndex` throws for, naming
  the case.
  - One creator per declaration, at `Dynamic` arguments (`EnumEqualityGenerator.creatorType`), which the IR finds by its name.
  - The code that calls the native asks for the creator of every enum of the program (`EnumEqualityGenerator.requestCreators`),
    as any of them can be the one held, and reads the program's enums as a whole, so a warm build types it again, and asks
    again, once one is added or removed. A program whose typed code never reaches the native types no creator, however many
    enums it names as values or puts in `Dynamic`; the dispatch calls only the creators of the enums with a descriptor.
  - A program that never makes a value of a held enum has every creator left out at assembly, with the argument readers
    (`IrTypeDescriptors.withoutUnusedReflection`): its output is the one it was before.
  - A generic enum held as a value is made at `Dynamic` arguments (`Box<Dynamic>`): as for any generic enum value in
    `Dynamic`, it converts back only to that instantiation (decision 6).
- **`EnumValue`** (`std.EnumValue`) is a type a value has. It is declared as an interface, which the pinned bootstrap
  compiler reads as the bound it was, but no type implements it: a class declaring it, directly or through an interface, is
  rejected, and an enum is one without declaring it (`TypeRelations.isEnumValueType`).
  - An enum value, a `Null` of one, or a value of a type parameter bound by `EnumValue`, converts to it boxed as for `Dynamic`
    (the conversion is `ToDynamic`, typed `EnumValue`), so its enum's reflective helpers are asked for as for `Dynamic`. It
    lowers to `Dyn` on every backend; it converts to `Dynamic`, `Dynamic` to it unchecked, and a cast takes it back to an
    enum, checked as from `Dynamic`.
  - `Type.enumIndex`, `enumConstructor`, `enumParameters`, `enumEq` and `getEnum` read it at run time, as a `Dynamic`, and
    `haxe.EnumValueTools` applies to it.
  - It is no runtime type of its own (decision 7): `value is EnumValue`, `Std.isOfType(value, EnumValue)` and `EnumValue`
    written as a value are `E1016`, pointing at `Type.getEnum(value) != null`.

### As built: phase 3

- **Finding a type by its path** (`Type.resolveClass(name)`, `Type.resolveEnum(name)`) runs `runtime.ClassOf.resolve` and
  `runtime.EnumOf.resolve`, whose natives (`__type_resolve_class`, `__type_resolve_enum`) are made per program that calls them
  (`IrTypeDescriptors.resolvers`): a comparison of the name with each path the search holds, in turn, as a field is found by
  its name (`IrObjectReflection`), giving that declaration's descriptor, and null for any other name.
  - The search holds decision 4's declarations (`IrTypeDescriptors.resolvable`): every class and interface (for
    `resolveEnum`, every enum) of the modules the program loads that are not the standard library's, and every standard
    library one declared `@:keep`. A module the program does not load is not part of it, as Haxe compiles
    only the modules it reaches. `resolveClass` of an enum, and `resolveEnum` of a class, is null.
  - The resolvers are made before the descriptors are known, so the descriptors they give are among the program's, with
    their bases; a program that never calls them has neither the natives nor any descriptor more.
- **Making an object of a held class** (`Type.createInstance(c, args)`, `Type.createEmptyInstance(c)`, with `c` a
  `Class<T>`): `Type` declares both as intrinsics, without a body (`StdlibNames`). The typer expands every call
  (`TypeReflection`): on a class named where it is written, with `createInstance`'s arguments an array literal, to the
  construction (`new`, or the object made without its constructor), which needs no descriptor; on any other, checked against
  `Type`'s declaration as the held enum calls are, to a call of `runtime.ClassOf.createInstance` or `createEmptyInstance`.
  Those call `runtime.ClassOf.create` and `createEmpty`, whose natives (`__type_class_create`,
  `__type_class_create_empty`) are made per program that calls them (`IrTypeDescriptors.classCreate`), as the enum one is:
  they compare the held descriptor with each class descriptor the program has and call that class's **creator**.
  - A creator (`$class-create:`, `$class-create-empty:`; provider operations `reflect-construct`,
    `reflect-construct-empty`) is typed per class from the construction a call on the class named makes, at `Dynamic`
    arguments: one construction per count of arguments its constructor takes, from its required ones to all, each argument
    read from the array and converted as from `Dynamic`; any other count throws. A default argument left out takes its
    default, and a private constructor is called as Haxe's `createInstance` calls it. The empty creator makes the object
    without running the constructor (decision 5).
  - A class has creators when it can make objects (`TypeReflection.makesObjects`): it has a constructor, it is no extern,
    abstract or value class (a value has no identity to hold), its type parameters accept `Dynamic`, and it is no
    representation of the `runtime` package. On any other descriptor (an interface too) the natives throw.
  - The code that calls a native asks for that creator of every class of the program (`TypeReflection.requestCreators`) and
    reads the program's classes as a whole, so a warm build types it again, and asks again, once a class is added or removed
    (`HeldClassCreationWarmEditMain`); the dispatch calls only the creators of the classes with a descriptor.
  - A program that never makes an object of a held class types no creator: a call on a class named where it is written is
    expanded, and `Type`'s declaration has no body, so it reaches no body of `runtime.ClassOf` (a body would be reached by the
    demand walk, and type every creator in a build that keeps what it types). Creators typed anyway are left out at assembly with the natives that
    call them (`IrTypeDescriptors.withoutUnusedReflection`).
  - A generic class held as a value is made at `Dynamic` arguments, as a generic enum is (decision 6).

## Scope

Phase 2 makes classes and enums values, `Class<T>` and `Enum<T>`, on HashLink, wasm32 and wasm-gc, with `Type.getClass`,
`getEnum`, `getSuperClass`, `getClassName`, `getEnumName`, `getInstanceFields`, `getClassFields`, `getEnumConstructs`,
`allEnums` and `typeof`, Haxe's `EnumValue` type, and Haxe's `haxe.EnumTools` on an enum (`Color.getName()`,
`Color.getConstructors()`, `Color.createAll()`). It also covers a class named as a value, for instance an extension
with a `Dynamic` first argument called on a class (`Main.twice()`, which Haxe passes `Class<Main>`), and `Type.enumConstructor`
and `Type.enumParameters` on a `Dynamic` or `EnumValue` value. `createEnum` and `createEnumIndex` on a held enum, first
sketched for phase 3, came with `allEnums`, as they share its creator. Phase 3 (`resolveClass`, `resolveEnum`,
`createInstance`, `createEmptyInstance` on a held class) was sketched at the end so that phase 2 did not block it, and has
landed ("As built: phase 3").

## What Haxe 4.3.7 does on HashLink

Run with the pinned compiler (`-hl`, default `-dce std`):

| Expression | Result |
|---|---|
| `Type.getClass(new Child()) == Child` | `true` |
| `Type.getClassName(Child)`, `(haxe.ds.StringMap)`, `(String)`, `(Array)`, of an interface `I` | `Child`, `haxe.ds.StringMap`, `String`, `Array`, `I` |
| `Type.getSuperClass(Child) == Base`; `Type.getSuperClass(Base)` | `true`; `null` |
| `Type.getInstanceFields(Child)` (`Base` has `a`, `m()`; `Child` has `b`, private `hidden`, `n()`) | `[n,b,hidden,m,a]`: each class from the object's up, its methods then its variables, private ones included |
| `Type.getClassFields(Child)` (`Child` has `sc` and a `@:keep` private `kept()`; `Base` has statics too) | `[sc,kept]`: the class's own statics only, private ones included |
| `Type.getEnumName(E)`, `Type.getEnum(B(1)) == E`, `Type.getEnumConstructs(E)` | `E`, `true`, `[A,B,C]` |
| `Type.allEnums(E)` (`B` has an argument) | `[A,C]`: the constructors without arguments |
| `Type.typeof` of an instance, `1`, `1.5`, `null`, `"s"`, `true`, `B(1)`, `{a:1}`, a function, `Child`, `E`, `[1]` | `TClass($Child)`, `TInt`, `TFloat`, `TNull`, `TClass($String)`, `TBool`, `TEnum($E)`, `TObject`, `TFunction`, `TObject`, `TObject`, `TClass(hl.types.$ArrayBase)` |
| `Main.twice()` with `using Main.Ext` and `twice(d:Dynamic)`; `Std.string(Child)`, `trace(Child)` | `$Main!`; `$Child`; `$Child` |
| `Type.getClass("s") == String`, `Type.getClass([1]) == Array`, `Type.getClass(1)` | `true`, `true`, `null` |
| `Type.resolveClass("Child") == Child`, `Type.resolveClass("Nope")` | `true`, `null` |
| With `-dce full`: `Type.getInstanceFields(Child)`, `getClassFields(Child)` | `[]` and `[kept]`: fields that DCE removed are not listed |

So on HashLink a class value is the class's global object (`hl.BaseType.Class`, the `global_value` of its `hl_type`),
an enum value's enum is the enum's (`hl.BaseType.Enum`, holding `__constructs__` and the values without arguments), and
the lists come from the runtime type, after DCE. A class prints with HashLink's `$` prefix. A structure, a class and an
enum are `TObject`.

## What Haxeon has today

- **Types as values exist only as `Std.isOfType`'s second argument**: the typer makes a `TClassRef`, IR has
  `TypeValue(output, type)`, HashLink lowers it to `OType` (the `hl_type*`), and Wasm to an `i32` runtime type id
  (`WasmTypeIdPlan`, hash-based and module-owned). `TClassRef` anywhere else is an internal error in `IrGenerator`
  ("Class references are only valid for static members").
- **HashLink's type table** has an `HObj` per class (`HlSymbolTable.internObject`), named by Haxeon's object name, with
  its base, fields (plus Haxeon's reserved patch slots, unnamed), the interfaces it implements, methods, and a global slot
  of the object's own type that nothing uses; an `HEnum` per enum with constructor names and payload types and no global.
  Statics are separate globals. Value objects are `HStruct`, structures `$anon:{...}` objects.
- **Wasm** objects carry the runtime type id (a header word on wasm32, a field on wasm-gc); names exist only where a
  table needs them: `EnumStringDescriptors` for enum printing, `IrObjectReflection` for `Reflect` on object layouts.
- **Dense class ids**: `IrClassIds` assigns each class an id, stable across a live session, and IR has
  `ClassId(output, object)` (`INTERFACE_VALUES.md`); no backend lowers it yet.
- **Exact-type tests**: `STRUCTURE_VALUES.md` adds `exactType(v) == C` (`OGetType` and an `OType` compare on HashLink,
  `ref.test` on wasm-gc, the header id on wasm32) for structure and erased-owner dispatch (`IrShapeDispatch`).
- **Enum values behind `Dynamic`** keep their concrete enum: an enum box carries its type, and `IrEnumDynamicDispatch`
  dispatches by testing each requested enum type in turn.
- **Generic specializations** have physical names (`Box<Int>` is its own class, a boxed `Tree<String>` is
  `Tree$enum-specialization:<hash>`, `EnumRuntimeType`), so a physical type is not a Haxe type.

## Design

### 1. One runtime descriptor per declaration

A `Class<T>` or `Enum<T>` value is a reference to a **type descriptor**: an instance of a runtime class
`haxeon.runtime.TypeDescriptor` (stdlib), one per class, interface or enum *declaration*, emitted as a constant global:

```haxe
final class TypeDescriptor {
	final kind:Int;                      // class, interface, enum, core type
	final name:String;                   // the Haxe path: "haxe.ds.StringMap", "Child"
	final base:Null<TypeDescriptor>;     // getSuperClass
	final instanceFields:Array<String>;  // getInstanceFields, Haxe's order
	final classFields:Array<String>;     // getClassFields
	final constructs:Array<String>;      // getEnumConstructs
	final values:Array<Dynamic>;         // allEnums: the constructors without arguments, boxed
	// phase 3: construct, constructEnum (closures), see below
}
```

- **Per declaration, not per physical type.** Every specialization of `Box<T>` and every boxed specialization of
  `Tree<T>` maps to the one descriptor of its declaration, so `Type.getClass(intBox) == Type.getClass(stringBox)`,
  as in Haxe. The name is the Haxe path, never Haxeon's object name. A structure's record (`$anon:`), an interface
  box, an inline enum lane or a value-array helper object has no descriptor: `getClass` of it is `null`, `typeof` is
  `TObject`.
- **The lists are the declared ones**, in HashLink's order (the class's methods, then its variables, then its base's,
  private ones included), never the physical fields: no reserved slots, scalar lanes or presence
  bits. They are compile-time constants built from the typed declarations.
- **Same on every backend**: the descriptor is ordinary IR (a generated global and its initializer), so wasm32 and
  wasm-gc need no new runtime code for names or lists, and the `IrInterpreter` runs it.
- **Built from the declaration alone**: its contents are a function of the declaration, so its digest is the
  declaration's (warm equals cold, and it fits the query engine's content digests).
- **Identity**: one global per declaration, so `==` on class values is reference identity on all targets.

Options for the value itself:

- **A: a descriptor object (recommended).** It boxes to `Dynamic` as an ordinary object, so `typeof(Child)` is
  `TObject` and `Std.string` can print it, and it is one model on all backends.
- **B: the backend's native type** (`hl_type*` on HashLink, the type id on Wasm). Free on HashLink, but a Wasm `i32` is
  not an object (boxed to `Dynamic` it is an `Int`), HashLink's `hl_type` names physical types (specializations,
  `$anon`, reserved slots), and statics are not on it. Rejected.

### 2. From an object or enum value to its descriptor

`getClass(o)` needs the descriptor of the object's class at run time. This is where it meets the structure-values
track: both read the object's exact class, the structure dispatcher to pick a layout, `getClass` to pick a descriptor.
One primitive per question:

- **`exactType(v) == C`** (is the object exactly of class `C`) stays `OGetType` and an `OType` compare on HashLink, the
  header or field id on Wasm, for `IrShapeDispatch`.
- **`getClass(o)` is a binary search on the object's stable type hash (option 2d, chosen when slice 3 was built).** The
  hash is `IrTypeIdentity.id(Obj(name))`, which every backend already answers for an object (the Wasm header or root
  field id, which is collision-free, mapped back to its hash; HashLink hashes the type's name on each call), and which
  the structure and enum dispatchers already search (`IrTypeHashDispatch`). Each arm confirms the class with an exact
  type test, as two hashes may collide; for a known class that test is a pointer compare on HashLink, a header compare on
  wasm32, and a root `ref.test` with a compare of the id field on Wasm GC. On Wasm the hash is a round trip (the exact id
  mapped to a hash and confirmed); it is the shared primitive, and HashLink has nothing nearer. The lookup grows with the
  logarithm of the classes, a class needs nothing of its own to be found, and the ids are stable across a live session
  without state.

Rejected:

- **2a: `ClassId(o)` indexing a descriptor table** (chosen first). It needs `ClassId` lowered on every backend, which on
  HashLink is a `$classId` method per class: code and a method-table slot in every class of a program that calls
  `getClass` once, and a live patch that adds the first call reloads every class. When the interface dispatch lowers
  `ClassId` for its own tables (`INTERFACE_VALUES.md`), `getClass` can index by it instead at no extra cost per class.

- **2b: HashLink's `global_value`.** HashLink reserves a global per `HObj` (Haxeon leaves it unused); set to the
  descriptor, `getClass` would be `OGetType` and the type's global, as genhl does. It ties the model to a VM-specific
  slot, and a live patch replaces `hl_type`s, so the identity would follow the physical type, not the declaration.
- **2c: a `$descriptor()` method per class.** A method per class, as 2a, for one question.

On a `Dynamic` value, `getClass` first tests the value's kind (null, number, bool, string, array, function, enum box,
object), as `Std.isOfType` does today, and only reads the class of an object. A structure-typed value is the object
itself (`STRUCTURE_VALUES.md`), so `getClass` of a structure that holds a class instance is that class, as in Haxe.

`getEnum(v)` on a value of a known enum type is a constant. On `Dynamic` or `EnumValue` it is its own IR operation,
`EnumDescriptorOf(value)`, lowered for now as the existing test chain of `IrEnumDynamicDispatch` (one arm per boxed enum,
linear in their number), so the lowering can later move to enum ids in the same table without changing its users.
`HEnum` gets no global. The same test chain serves `Type.enumConstructor` and `Type.enumParameters` on `Dynamic` (the
descriptor's `cases()[index]`, and a per-enum generated reader for the arguments, as phase 1 writes them out inline).

### 3. Typing

- **Types.** `Class<T>`, `Enum<T>` and `EnumValue` become types of the typer: `Class<T>` and `Enum<T>` lower to
  `Obj(TypeDescriptor)` in IR whatever `T`; `EnumValue` lowers to `Dyn` (an enum value that has lost its enum is boxed
  like any enum behind `Dynamic`). Every enum value converts to `EnumValue`; a class value to `Class<Dynamic>`; both to
  `Dynamic`. `T:EnumValue` is accepted as a constraint, which lets Haxe's `haxe.EnumTools` be ordinary stdlib code (and
  phase 1's typer-provided `EnumValueTools` move into it).
- **A type name in value position** (`var c = Child;`, `f(Child)`, `Main.twice()`) is the descriptor:
  `TClassRef(name)` gets the type `Class<Name>` (or `Enum<Name>`) and lowers to a new IR instruction
  `TypeDescriptor(declaration)`, which carries the declaration's identity, not a physical type; each backend lowers it
  to a read of the provider row's global (not a `GlobalGet` of a named global, which would add another `$`-name family,
  against ADR 0003 decision 5). This replaces today's internal error. `Name.member` stays a static access.
  An extension whose first argument is `Dynamic` or `Class<T>` (or `Enum<T>`) then applies to a class named as a
  value, as Haxe does (`fields.ml` types the class as `TAnon` of its statics and unifies it with `Dynamic`); today
  `CallResolver.typeMethodCall` refuses an extension on a `TClassRef` receiver.
- **Folding.** Where the type is known where it is typed, `Type.getClassName(Child)`, `Type.getEnumName(E)`,
  `getEnumConstructs(E)`, `getSuperClass(Child)`, `Color.getName()` and `Color.createAll()` need no descriptor read; the
  typer can fold them to constants, so a program that only uses them with type names needs no descriptor at all. This
  is an optimization, not a second semantics: both paths read the same declared lists.
- **Null safety.** Haxe's signatures return `Class<T>`, which may be null. Haxeon keeps null in the type where a call
  can return it: `getClass(o:Dynamic):Null<Class<Dynamic>>`, `getSuperClass`, `resolveClass` and `resolveEnum` return
  `Null<...>`; `getClass(o:T)` for a non-null class type `T` returns `Class<T>`; `getEnum(e:EnumValue):Enum<Dynamic>`.
- **`typeof`** returns Haxe's `ValueType` enum (stdlib), built from the kind test above: `TClass(descriptor)`,
  `TEnum(descriptor)`, `TObject` for structures, descriptors and dynamic objects.

### 4. Pruning, providers and warm builds

- A descriptor is a provider row `(declaration, type-descriptor)` (`PROVIDER_INVENTORY.md`), generated from the
  declaration only, so its fingerprint is the declaration's and a warm build agrees with a cold one
  (`HELPER_OWNERSHIP.md`).
- The walk reaches a row from a `TypeDescriptor(T)` instruction (a typed operation with a subject), and from a dynamic
  site with no subject (`getClass`, `getEnum`, `typeof` on `Dynamic`): edge 4 of `REACHABILITY_WALK.md`, the rows of
  every *created* type. A class that is never created has no instance to ask about, so its descriptor is not kept for
  `getClass`; `getSuperClass` reaches the base's row from the subclass's.
- A descriptor names fields and constructors but holds no function, so it keeps no code alive. `allEnums` reaches the
  enum's constructors without arguments (they are constants).
- Live patching: descriptor globals are kept across a patch like static fields, and replaced only when the
  declaration's digest changes. The `getClass` search is regenerated by each patch (the type hashes do not change) and
  reads the kept globals. A changed declaration gets a new descriptor, so a class value held from before the patch
  compares unequal to the new one: that is the patch semantics, as for any value of a replaced type.

### 5. Phase 3: names and construction

Built as sketched here, but for the adapters: a class's creator is reached through a per-program native, as an enum's is,
rather than held by the descriptor ("As built: phase 3").

- `resolveClass(name)` and `resolveEnum(name)` read a generated name table of descriptors. Which declarations it holds
  is the real question, because a name in a string defeats the walk. Options:
  - **3a (recommended): Haxe's `-dce std` rule.** A reachable `resolveClass` or `resolveEnum` site roots every
    declaration of the program's own modules (not the standard library's) and every `@:keep` declaration, with their
    constructors; a program that never calls them keeps nothing more. Equal to Haxe's default.
  - **3b: only `@:keep` declarations and created ones.** Smaller, but `resolveClass("Plugin")` of a class only named
    in configuration returns null where Haxe finds it.
- `createInstance(c, args)` calls a generated adapter of the constructor, `(Array<Dynamic>) -> Dynamic`, held by the
  descriptor (a closure field) and generated only for rooted declarations; arguments are checked casts, as a `Dynamic`
  call's are.
- `createEnum`, `createEnumIndex`: built in phase 2 ("As built"), with a creator per enum that a per-program native
  calls, rather than one the descriptor holds, so a program that makes no value of a held enum keeps no creator.
- `createEmptyInstance` makes an object whose fields have not been initialized. A non-nullable reference field is then
  null, which Haxeon's null safety rules out (decision 5).

## Slices

1. Typer: `Class<T>`, `Enum<T>`, `EnumValue`, type names as values, folding of the known-type calls, `Main.twice()`.
   No runtime change; anything that needs a descriptor is `E1007` with a pointer to slice 2.
2. Descriptors: the stdlib class, the provider rows, `TypeDescriptor(T)` in IR and its lowering (a global read) on the
   three backends, `getClassName`/`getEnumName`/fields/constructs on values, `allEnums`, printing.
3. Object to descriptor (the type-hash search, option 2d), `EnumDescriptorOf`, `getClass`, `getEnum` and `typeof` on
   `Dynamic`, `enumConstructor` and `enumParameters` on `Dynamic` and `EnumValue`; `haxe.EnumTools` as stdlib code.
4. Phase 3: `resolveClass` and `resolveEnum` by decision 4, `createInstance` and `createEmptyInstance` on a held class
   (landed, "As built: phase 3").

Each slice is differential against Haxe on HashLink and in the Wasm parity corpus.

## Decisions

Taken by the user (2026-12-04), for phase 2:

1. **Null in results**: null stays in the type: `Null<Class<...>>` where a call can return null (above).
2. **Printing a class value**: the plain name (`Child`, `pack.Child`), the same on every target; the differential tests
   against HashLink's `$Child` take an exception for it.
3. **Instance fields after pruning**: the declared fields, whatever the walk keeps, so the result does not depend on the
   build mode.

Taken with phase 2's last slices (2026-12-12), and for phase 3 when it is built:

4. **Phase 3 retention**: 3a, Haxe's `-dce std` rule. A reachable `resolveClass` or `resolveEnum` roots the program's own
   declarations and every `@:keep` one; a program that never calls them keeps nothing more. 3b would make
   `resolveClass("Plugin")` null for a class named only in configuration, a silent difference from Haxe that no diagnostic
   can point at.
5. **`createEmptyInstance`** on a held class: as on a class named where it is called today (`TypeReflection`), the object
   is made without running its constructor and its variables hold their type's default, null for a reference; a field is
   then never-null only where every object of the class is constructed (`IrNonNullFields`), so no code relies on a
   non-null field that may be null. Not providing it, or only for classes whose fields all accept null, would leave
   Haxe's deserializers (`haxe.Unserializer`) without the call they are built on.
6. **A generic enum held as a value** is made at `Dynamic` arguments. A value made at the instantiation its caller expects
   would need that instantiation at run time, which a descriptor, one per declaration, does not hold; a value of `Box<Dynamic>`
   converting to `Box<String>` would need a conversion between instantiations, which no other value in `Dynamic` has.
7. **`EnumValue` is no runtime type**: a test against it and its name as a value are rejected, as Haxe rejects them (it is
   an abstract there). A test answering "is an enum value" would need the enum search of `Type.getEnum` behind every such
   test; `Type.getEnum(value) != null` says that cost where it is written.

Phase 2 also makes `Std.isOfType`, `Std.downcast` and `Std.isExactType` ordinary functions over type values, so the
typer no longer names them (ADR 0007). As built, they are declared externs with one builder (ADR 0020's form): the type
argument is an ordinary value. The core types are values too: `Int`, `Float`, `Bool`, `Array`, `Int64` and `Bytes`
written where a value goes are a `TypeValue<T>` (`std.TypeValue`), the type every type value converts to, and
`Std.isOfType` takes one. A type value tests with `isInstance` and casts with `downcast`; a `Class<T>` also has
`isExactInstance`. Those methods are the held test; a type named where it is written is tested with `is`.

## Review by haxeon-e4 (IR and HashLink owner, 2026-11-19)

haxeon-e4 agrees with the model: one descriptor per declaration, declared lists independent of pruning, ordinary IR on
every backend, a provider row keyed by the declaration. Its answers, folded in above:

1. Object to descriptor: option 2a (since replaced by 2d, for the cost per class). `ClassId` is lowered on HashLink as
   the `cid()` method; `exactType` stays `OGetType` for `IrShapeDispatch`. Not 2b (VM-specific, and the identity would follow the patched `hl_type`).
2. A typed instruction, `TypeDescriptor(declaration)`, not a named `GlobalGet`.
3. Enums: the `IrEnumDynamicDispatch` chain for slice 3, behind `EnumDescriptorOf(value)`; no `HEnum` global.
4. Patches: descriptor globals kept like statics, replaced on a declaration digest change; the table regenerated per
   patch; a held class value of a changed declaration compares unequal.
5. Descriptor contents from the declaration alone; slice 1's folding is kept.
