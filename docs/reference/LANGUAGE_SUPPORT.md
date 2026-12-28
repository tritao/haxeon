# Language support

## Compatibility at a glance

| Area | What to check when moving Haxe code |
|---|---|
| Syntax and types | Classes, interfaces, enums, abstracts, generics and pattern matching are in the subset below. See [Not yet supported](#not-yet-supported) for differences in typing, structure conversion and array access. |
| Standard library and `sys` | See the supported operations below and the [standard library gaps](#not-yet-supported). Compile the modules you use for the intended output. |
| Metadata and macros | Supported metadata includes `@:nullSafety`, `@:allow` and `@:hlNative`. The CLI translates `--macro nullSafety(...)` into checker settings. There is no macro execution environment; generate ordinary `.hx` files before the build. See [Haxe command lines](cli/build-run.md#filehxml). |
| Conditional compilation | Use `#if` with a define passed as `-D` or through the project's [`defines` setting](MANIFEST.md#settings). Check the branch for each target. A declaration that exists on some targets only is marked `@:only(hl, wasm32)`: on other targets it is left out, and a use of it says where it is available. |
| Platform APIs and externs | Check target-specific imports against the output you build. See [HashLink bindings](#source-declared-hashlink-bindings), [C header import](#c-header-import) and [WebAssembly](WASM_BACKEND.md). |

## Supported language features

The current subset includes:

- `Int`, `Bool`, `Float`, `String`, nullable values, and dynamic values
- Local variables, functions, methods, recursion, and expression statements
- Classes, interfaces, anonymous structures, enums, and enum abstracts
- `value is Type`, a type test at run time, as in Haxe 4.2: subclasses and interfaces count, generic arguments are
  erased, and an abstract cannot be tested (it has no run-time type). An `Int` is a `Float` (every Int converts to one
  exactly), so `1 is Float` holds on every target; a Float is never an `Int`, not even a whole one like `2.0`. It binds
  as tightly as `==`, so `a is A && b` needs no parentheses. `is` is a word only between a value and a type name, so it stays usable as a name.
  A test that holds narrows the local, parameter or field it reads: in the branch of an `if`, `while` or `? :`, after
  `if (!(x is T)) return;`, on the right of `x is T &&` and `!(x is T) ||`, in the filter of a comprehension
  (`[for (m in members) if (m is Widget) m]` is an `Array<Widget>`), and in a closure made there when nothing writes the
  value. A test adds a type and takes none away: a `Base` that is a `Named` has the members of both and converts to both, without
  a cast, and so does a value of one interface that is another. Each later test adds its own. Where one type has to be chosen
  the tested one is: `[for (b in bases) if (b is Named) b]` is an `Array<Named>`, and a type parameter infers `Named`. A
  member both types declare is the tested one's. Numbers narrow too: a `Dynamic` that is a `Float` reads as one, converted when it holds an Int, and passes on what it
  holds where a `Dynamic` is wanted, so it still tests as an `Int`. A narrowed value converts only as its new type does: a
  `Dynamic` that is a `UInt64` is not read as a `Float` without a cast. A test never widens: a `Child` that is a `Base` stays a `Child`.
  An element narrows too (`if (list[0] is Named) list[0].name`), read by a constant index or by a local, parameter or field
  nothing has written since, and so does a map's entry. Any write of an array's element, a method that moves elements and a
  call that may do either ends it: another variable may hold the same array.
  In an `async` function a test holds over an `await` for a `final` local, a `final` field of one, and a local or parameter
  that nothing writes meanwhile; writing one local never ends what is known of another. Other code runs during an `await`, so
  it ends what is known of a mutable field, of an element and of a local that a closure writes.
  A test against `Array` or a generic class narrows nothing, since the type arguments are not known, and writing them
  (`x is Box<Int>`) is an error.
- `value as? Type`, a safe cast (not in Haxe): the value as a `Type` when `value is Type` holds, else null, so its type is
  `Null<Type>`. The value is evaluated once, null gives null, an Int read `as? Float` converts, and a struct is a copy. It takes
  the types `is` takes and binds as tightly, so `value as? Foo ?? other` needs no parentheses and `(value as? Foo)?.name` does.
  A generic class is named alone (`value as? Box`), its arguments `Dynamic`. `as` is a word only after a value and with
  its `?` written against it, so it stays usable as a name (`flag ? as : other`).
- Abstract classes, as Haxe 4.2 has them: an `abstract class` is never constructed itself, only its subclasses are,
  and its `abstract function`s are declared without a body, with their argument and return types written. Every
  concrete subclass writes each abstract method it inherits, without `override`, and `super` cannot call one. An
  abstract class that implements an interface declares the interface methods it leaves to its subclasses as abstract.
- `super.method()` calls the base class's method from a method's lambdas and local functions too, however deep, and from an `async`
  method before and after an `await`.
- Final classes, as in Haxe 4: no class may extend a `final class` (E1007 at the subclass). `final` goes before
  `class`, before or after `extern`. An abstract class cannot be final, and a struct is not declared final, since no
  struct can be extended.
- An enum declares methods and static members as a class does (a Haxeon extension, so stock Haxe rejects it): instance
  methods take the value as `this`, named or implicit (`switch this`, `components()`), static methods and `static var` or
  `final` fields belong to the enum (`Kind.parse("pair")`, `Kind.ALL`), and members are private unless written `public` or
  `internal`. A member cannot share a name with a case. A method may declare type parameters of its own
  (`function map<U>(f:T->U):Slot<U>`), inferred at each call from its arguments and expected result as a generic class
  method's are.
- An enum declares per-case constants (a Haxeon extension): `final components:Int;`, optionally with a default
  (`final vector:Bool = true;`), which each case sets as a struct literal after its payload (`Pair {components: 2};`,
  `Circle(radius:Float) {sides: 0};`). Every case sets every constant that has no default, once, to a compile-time
  constant (a literal, `null` for a nullable constant, a case of a payload-free enum, or an operator over constants) of
  type `Int`, `Float`, `Bool`, `String`, a payload-free enum or `Null` of one. A read (`value.components`, `Pair.components`,
  `components` in the enum's methods) is the case's value, folded where the case is known; a constant is never
  assigned.
- A raw-value enum (a Haxeon extension) gives each payload-free case a code of an `Int` or `String` raw type:
  `enum PixelFormat:Int { Rgba8 = 1; R8; }`. An omitted `Int` code counts up from the previous one, an omitted `String`
  code is the case name, and codes are compile-time constants, unique in the enum. The code is the value's
  representation, so native and wire boundaries cost nothing. Conversion is explicit: `rawValue` gives the code, and
  `E.fromRaw(code)` the case or `null`. In its methods `this` is the enum value, and a `switch` over it covers every case,
  with an implicit default that throws a `haxeon.UnmatchedValue` for a code this build does not know. It declares methods and static members as
  any enum does, but no type parameters or per-case constants.
- A raw-value enum or a `Flags` enum abstract prints its names wherever it becomes a String with its type known:
  concatenation, interpolation, `print`/`println` and `toString()` (`Button`, `Access[Read | Write]`; an undeclared raw
  value prints as `Kind(9)`, and a nullable one as `null`). As a `Dynamic`, which `Std.string` and `Sys.println` take, it
  is its raw value and prints that.
- A bare name is an enum abstract's value where Haxe makes it one: in the abstract's own code and module, where the
  abstract is imported (`import pack.Kind`, `import pack.Kind.*`, which also imports an enum's constructors), and where a
  value of the abstract is expected. An abstract elsewhere in the program, its own package's included, does not put its
  values in scope, so a value named `Type` or `Array` there hides nothing.
- Inside a constructor pattern, constructor, array and structure patterns nest in any order, as in Haxe, each part
  binding or comparing as at the top: `Group([Circle(r), Dot])`, `Tagged({name: "t", shape: Group([_, Circle(1)])})`.
- A switch over an enum without a default covers it through patterns nested at any depth: `Err(Unreadable(Empty))`,
  `Err(Unreadable(BadDigit(_)))` and `Err(OutOfRange(_))` cover `Err`, each payload position split into its values (an
  enum's constructors, `true` and `false`, a closed enum abstract's values; any other type only by `_`). An array pattern
  inside a constructor covers no value for certain, nor does a structure pattern that tests a field; one whose fields are
  only names and `_` (`Named({name: n})`) covers what the constructor around it covers.
- A case with a payload named without a call is its constructor as a function, as in Haxe: `Shape.Circle`, or a bare
  `Circle` where a function returning its enum is expected or where it is the one case of that name in sight
  (`[1.0, 2.0].map(Circle)`, `result.mapErr(ConfigError.Unreadable)`). A generic enum's case takes its type arguments
  from the expected function type.
- Expected-type enum constructor resolution propagates through generic type arguments (a deliberate difference from
  stock Haxe): in `take(new Box(Set(1)))` where `take` expects `Box<Ins>`, Haxeon carries `Ins` into `new Box(...)`
  and resolves bare `Set(1)` as `Ins.Set(1)` even if another enum in scope declares `Set`. (Compiler sources built
  with stock Haxe must still qualify such constructors.)
- A function-typed parameter does not outlive the call unless it is marked `@:escaping`:
  `function onChange(@:escaping listener:Int->Void)`. Error `E1034` names each one a body keeps without the mark (stored,
  returned, captured by a closure that may outlive the call, or passed to a parameter that keeps it), with a fix that
  marks it. Calling it, comparing it with null, passing it to
  a parameter that does not keep it, and capturing it in a lambda or local function that is only called keep nothing. A
  nullable or optional function parameter, a field and a local always may escape. The mark is part of the function type,
  written there as `(@:escaping f:() -> Void) -> Void`: a function that keeps its argument is not a value of a type that
  promises not to, and an override or interface implementation may drop the mark but not add it. The rule is a package's
  choice: a package whose manifest leaves `closureParameters` at `"escaping"`, a project's default, may keep its parameters
  without the mark, except where a method stands for a checked package's method, which it is checked against; the standard
  library and Haxeon's packages check it ([MANIFEST.md](MANIFEST.md#closure-parameters)).
- The prelude declares `Result<T, E>` (`Ok(value)`, `Err(error)`) for failures a caller is meant to handle, with
  `isOk`, `isErr`, `map`, `mapErr`, `andThen`, `unwrapOr` and `unwrap`, which throws for an `Err`. A failure that is a
  bug throws instead.
- The prelude is what every module sees without an import: `Result`, `Class`, `Enum`, `TypeValue`, `EnumValue`, `MustUse`,
  `Equatable`, `Hashable`, `Comparable`, `Reference`, `Diffable`, `Observable`, `Flags`, `Disposable`, `Exception`,
  `ValueException`, `RuntimeError`, `RuntimeErrorKind` and `SourceLocation`, declared in `std`
  (`std.Result`). A module's own declarations, its imports, its package's types and the root package's shadow a prelude
  name, so a program may declare its own `Result`.
- Without an import, a module sees its own declarations and, as in Haxe, each module's own type in its package or a
  package around it, the nearest first, then in the root package: `ui/widgets/Panel.hx` sees `ui.Shade` declared in
  `ui/Shade.hx`. A type declared beside a module's own type (`enum Shade` in `ui/Enums.hx`) is named through an import
  (`import ui.Enums.Shade;`, or `import ui.Enums;` for all of them) or through its module (`Enums.Shade`), in the root
  package too. What a name means therefore depends only on the module's own text and on which files exist, never on
  which other modules a build has loaded.
- A value whose type implements the prelude's marker interface `MustUse` (a `Result`) must be used: an expression statement
  that computes one, or the expression body of a lambda that returns `Void` and computes one, is `E1033`. `_ = value;`
  evaluates a value and drops it on purpose, as a statement or as a lambda's body (`item -> _ = save(item)`); `_` names
  no variable there, and `_ = value` is not a value itself.
- `Void` is the unit type when it is a type argument: a parameter or payload of type `Void` takes no argument, so
  `Ok()` makes a `Result<Void, E>`, `case Ok():` matches it, `unwrapOr()` takes nothing, and `() -> 7` or a
  `function f():Void` stands for a `T->U` at `T` = `Void`. `Future<Void>` and `Promise<Void>.complete()` work the same
  way. A `Void` value stores nothing, and `Void` satisfies `Equatable` and `Hashable`. A generic function does not infer
  `T` = `Void` from a lambda that leaves an argument out; the call names it, `apply<Void>(() -> 1)`.
- `try value` with no `catch` takes a `Result`: it gives the `Ok` value, and for an `Err` returns that error from the
  enclosing function or lambda, whose result must be a `Result` with the same error type (`try read(path).mapErr(f)`
  converts one first). It is a prefix operator, as `!` is: `try a() + 1` adds to the value. An unannotated function's
  result becomes a `Result` with that error type. A `try` that a `catch` follows is Haxe's `try`/`catch`.
- A switch over an enum abstract without a default covers every declared value, as one over an enum covers every
  constructor: a missing value is `E1021`, naming it, and a switch that covers them all returns on every path when its
  arms do. A value outside the declared set (a native code newer than its binding, or a cast) throws at the switch.
  `Flags` combine their values, so their switches still need a default.
- A switch over a nullable `Int`, `String` or enum abstract matches `case null` apart from its values. A catch-all or
  capture binds the nullable value. Without a default, a switch over a nullable enum abstract covers its values but need
  not match `null`, as one over a `Null<Enum>` need not: a null its arms leave throws "Null access" (Haxe 4.3.7 on
  HashLink leaves it unmatched and goes on past the switch). A value pattern matches a nullable enum abstract argument
  by name (`case Maybe(A):`), and naming every value there covers the constructor, as naming every constructor does.
- A case value, at the top of a case, in an array or tuple element, in a structure field or in a constructor's payload,
  is what Haxe allows: a constant (an inline constant folds to one: `Limits.MAX`, `-1`), an enum constructor or an enum
  abstract's value, or `null`. Any other expression (`case 1 + 1:`, `case [origin]:` with `origin` a value) is `E1019`;
  compare it in a guard, `case v if (v == origin):`. An array pattern in an array (`case [[1, x], _]:`) matches that
  element as an array, binding its names, as Haxe's does.
- A tuple switch (`switch [a, b]`) without a default covers every tuple when it is used as a value. As a statement it follows
  Haxe's matcher: the first element it decides on may leave values of an Int or String unmatched (such a tuple runs no case),
  but the values its cases name must each be covered in the later elements, and an enum or Bool element must be covered
  constructor by constructor (`E1021` names a missing tuple, `[1, Circle]`).
- Structure patterns, `case {x: 0, y: y}:`, on a structure or a class instance, as Haxe matches them: a case matches the
  fields it names, each against its own pattern (a constant, an enum pattern, a capture, `_`, or a nested structure,
  `{at: {x: 1}}`), and `p = {x: 0}` or `{at: inner = {y: 1}}` captures the value or a field. Their coverage is a tuple
  switch's over the fields the cases name (above): an enum field is covered constructor by constructor, an Int field only
  by `_` (or, in a statement, not at all). A case of such a switch is a structure pattern, a capture, `_` or `null`. A
  structure pattern never matches null: a null subject reaches the first case that matches null (`null`, `_` or a name),
  else the default, before any field is read. `E1021` names a missing case as a structure of the fields the cases read
  (`{shape: Square}`). A structure pattern below a constructor or in an array (`case Some({name: n}):`,
  `case [{x: 0}, _]:`) matches that part as the whole subject of a switch of its own, as an extractor of it would
  (`_ => {name: n}`, below); so does an array pattern in an array. A null part matches no structure there either, and goes
  on to the later cases (`case Labeled(null, size):`). Coverage does not ask for a null part: one no case matches
  reaches the default, or else fails with "Null access", as a null subject does at the root. Haxe 4.3.7 instead reports a
  nullable constructor argument a structure leaves (`Unmatched patterns: Some(null)`), but not a tuple element, so Haxeon
  takes the root's rule for both.
- A switch over any other value (a class instance, a structure, a function) whose cases are only `_`, names, captures of
  them, or `null`, as Haxe allows (`switch point { case null: ...; case p: ... }`).
- Extractor patterns, `case expression => pattern:`, as Haxe matches them: `expression`, in which `_` is the value
  (`_.length => 3`, `parse(_) => Some(value)`), is evaluated only when no earlier case matched, once for a run of cases
  that share it, and its value must match `pattern`; `name = expression => pattern` also binds the value. The cases after
  them match the value itself again. Coverage is that of each run's value (an enum constructor by constructor). An
  extractor may stand inside another pattern, where `_` is the part it replaces: an enum argument (`Some(_.length => 3)`),
  an array or tuple element (`[_ * 2 => 4, _]`), a structure field (`{name: _.length => 3}`) or a `.match` pattern. Such a
  case matches its outer pattern first; consecutive cases that differ only in the extractor's pattern evaluate it once, as
  Haxe does, and one whose pattern cannot fail (`_.length => n`) covers what the outer pattern covers. In a tuple switch,
  as in Haxe, an extractor reads an element, never the whole tuple (`case _.length => 2:` there is `E1019`).
- Type patterns, `case name is Type:` (not in Haxe): the case matches a value for which `value is Type` holds and binds it, as
  a non-null `Type`, in the guard and body (`case error is Failure if (error.code > 0):`); `case _ is Type:` only matches. They
  take the types `as?` takes, test any subject in the order written, and stand inside other patterns too (`case Some(n is Int):`,
  `case [a is Int, _]:`). A null is of no type, so it goes on to the later cases. A type test covers no value for certain: a
  switch used as a value ends in `case _:`, a name or a default (`E1021` otherwise).
- A switch over `Bool` without a default covers `true` and `false` (`E1021` names the missing one), as a statement too,
  and lowers to a branch on the value. One over `Null<Bool>` need not match `null`: a null reaches `case null`, the
  default or an unguarded catch-all when the switch has one, and otherwise reads as `false`, as Haxe's `if (subject)`
  does on HashLink.
- `null` in a switch follows Haxe's matcher: the value the switch decides on first need not match `null` (a null
  there throws "Null access"), but a `Null<Enum>`, `Null<Bool>` or nullable closed enum abstract decided on below it
  must (Haxe 4.3.7 fails with `Not_found` naming a missing one of the last kind; Haxeon reports it), by `case null` or a
  pattern that leaves it open: a constructor argument (`case Wait(null):` beside `Wait(Jump(_))` and `Wait(Return)`) or
  a tuple element matched under another element's constructor (`case [Move(_), null]:`). `E1021` names the missing case.
- `@:noReturn` on a function or method declares that a call to it never returns: after `if (value == null) fail();`
  the value is known not to be null, and a function may end in such a call where a `return` would otherwise be due. The
  body must throw (or call another `@:noReturn` function) on every path and contain no `return`, and every override of a
  declared method must be declared too. It is a declaration, never inferred from a body; Haxe ignores the metadata, so
  the same source builds there with a `return` placeholder after the call (which Haxeon accepts).
- `@:borrowed` on a method, property, field, local or local function says that another owner disposes of the `std.Disposable` it gives. It
  changes nothing at run time: the lint rules [`unclosed-disposable` and `undisposed-field`](../learn/linting.md#opt-in-typed-and-workspace-policy-rules)
  read it. It takes no arguments (`E1024`).
- `try`/`catch` binding `Dynamic`, `Int`, `Float`, `Bool`, `String`, a class, an interface or an enum
  (`catch (e:haxe.io.Error)`); a clause catches the values of its type and lets the others reach the next clause. A bare
  `catch (e)` catches `Exception`, as in Haxe 4.2. In `Strict` code a catch of `Dynamic` warns (`W1011`, `catch-dynamic`), and
  so does throwing a value that is no `Exception` (`W1010`, `throw-non-exception`).
- In unchecked code a nullable `Int`, `Float`, `Bool` or `Int64` reads as the plain type wherever one is needed, null giving its default (0,
  0.0, false), as in Haxe: an assignment, argument or return (`var count:Int = map.get(key)` is 0 for a missing key), an
  arithmetic, bitwise or ordering operand, `++` and `--`, a condition, an array index, a range bound or the receiver of a
  method call (`map.get(key).abs()`). `==` and `!=` still
  see null, and so does a join: `flag ? map.get(key) : 5` and `[map.get(key), 3]` stay nullable. Because the null goes
  away silently, each such read warns (`W1001`), with a fix that writes the default out (`map.get(key) ?? 0`); a value
  checked against null first does not warn.
- A nullable abstract over a number has no default: it is not read as the abstract in an assignment, and a method is not
  called on it until it is checked against null (`E1002`), as `text.find(needle)` must be before its index is used.
- `Array.pop` and `shift` return `Null<T>`, null when the array is empty, as in Haxe.
- A local a body never reads warns (`W1005`), with a fix that renames it `_name`; a name starting with `_`, a parameter
  and a `scoped` local do not. Haxe reports unused locals only in its editor diagnostics, not when it compiles.
- A private declaration its module never names warns (`W1006`): a private module-level variable, a private type, or a
  private member of an abstract, an enum or a private class.
- `@:noWarning("unused-local", ...)` on a type, field or function silences the named warnings inside it, and
  `@:noWarning` alone every warning; a name no warning has is an error (`E1024`). A project sets levels per package with
  `warnings` (MANIFEST.md).
- Closures with generated environments and shared cells for mutable captures
- Haxe's `Lambda` over arrays, maps and iterables, `flatten` and `flatMap` included. A callback's result that names a type
  parameter nothing has fixed yet is a type variable its body fills, as in Haxe: `Lambda.flatMap(words, w -> w.split(""))`
  returns an array as the `Iterable<S>` it declares, and a statement body makes it Void.
- Key/value iteration as in Haxe: `for (key => value in x)` and key/value comprehensions over a class or structure,
  through `x.keyValueIterator()` or over `x` itself when it is an iterator of `{key, value}`; the
  `KeyValueIterator<K, V>` and `KeyValueIterable<K, V>` types, which a class with a `keyValueIterator()` converts to;
  `keyValueIterator()` on a map (`std.builtin.MapMethods`: its keys taken when the iterator is made, each value read when
  `next()` reaches it), an array or a `ReadOnlyArray` (`std.builtin.ArrayMethods`), and a String with `using StringTools`.
  Arrays and maps also pass directly to `KeyValueIterable<K, V>` parameters.
- Arrays and compiler-owned primitive, string, and reference array operations
- `Map` keyed by `String`, `Int`, an enum, or a struct that conforms to `Hashable`, holding primitive, reference or
  value-class values. A class, interface or anonymous structure key is compared by identity, as in Haxe: the map is an
  `ObjectMap`.
- Haxe's map classes: `haxe.ds.StringMap`, `haxe.ds.IntMap` and `haxe.ds.ObjectMap`, with `haxe.Constraints.IMap` and
  `haxe.iterators.MapKeyValueIterator`. `StringMap` and `IntMap` are written in Haxe over `std.collections.HashMap`, one
  class per value type, so `Int`, `Float`, `Bool` and struct values are stored unboxed. Unlike Haxe, they are classes of
  their own and not a `Map` (a `StringMap<V>` does not convert to `Map<String, V>`), and `IMap` has no `copy()`: each
  map's `copy()` gives its own class, and an implementation must match an interface's return type exactly.
- Arithmetic, bitwise operations, comparisons, string operations, and casts
- `if`/`else`, `switch`, `while`, `do`/`while`, `for`, `break`, and `continue`
- Capture patterns: `name = pattern` matches what `pattern` matches and binds the matched value, as a whole case
  (`case moving = Fast | Slow:`), an enum payload (`case Group(lead = Circle(_), _):`), an array element
  (`case [first = 1, _]:`). Over alternatives it binds whichever one matched.
- `value.match(pattern)` on an enum value (a constructor without arguments too, `Empty.match(_)`) says whether the value,
  evaluated once, matches the pattern: nested patterns, constants, `_` and alternatives (`Circle(_) | Rect(1, _)`). As in
  Haxe, the pattern binds no names: a capture there (`shape`, `Circle(radius)`, `s = Circle(_)`) is `E1019`, "Pattern
  variables are not allowed in .match patterns".
- A bare lowercase capture shadows outer names in the case's guard and body, including locals, fields, module-level
  functions and imported functions. Bare uppercase names resolve as references, such as enum constructors, enum abstract
  values and static inline constants. An unknown uppercase name reports an error at the identifier.
- Array iteration and comprehensions
- Views of arrays and maps without a copy, `std.collections.ReadonlyArray`, `ReadonlyMap`, `Span` and `ReadonlySpan`
  ([COLLECTIONS.md](COLLECTIONS.md#read-only-arrays-maps-and-spans)); a loop over a span reads it by index and makes no iterator
- A generic function's type parameter is inferred through an argument's implicit conversion, as in Haxe: an `Array<Int>`
  passed as a `ReadonlyArray<T>` makes `T` Int
- An abstract can overload arithmetic and comparisons with static methods marked `@:op`, for example
  `@:op(A + B)`, `@:op(-A)` and `@:op(A < B)`. A comparison must return `Bool`. If both operands' abstracts
  supply matching overloads, the call is ambiguous.
- Static initialization runs in Haxe's order: every class's `static function __init__()` first, then the static
  initializers, class by class, each class's in declaration order. Classes go module by module in path order, each
  module's in declaration order, after the classes their static initialization reaches (a base class, and the classes
  whose statics, static methods or constructors it uses). A static read before its initializer runs reads its default
  (`0`, `false`, `null`), and initializers that read each other in a cycle compile, as in Haxe. Such a cycle warns as
  Haxe does (`W1002`, "maybe loop in static generation of A", at the class), once per class where Haxe repeats it.
- Exceptions. `Exception`'s `details()` and `stack` (Haxe's `haxe.Exception` is the same type), and `haxe.CallStack`, print Haxe's HashLink format, except
  that a static method's frame names its class in the `$Class` form, a lambda's frame has another name, and inlined
  frames differ.
- Simple `typedef` aliases and generics, including typedefs of anonymous structures that refer to themselves
  (`typedef Tree = {children:Array<Tree>}`), directly, through `Null<>`, in pairs, or per generic instantiation.
  A cycle that does not pass through a structure (`A = B, B = A`, `A = Array<A>`) is still an error.
- A typedef without type parameters that names a type, in a module declaring nothing else, is another name for it in
  every use: `class Failure extends haxe.Exception`, `new haxe.Exception(...)` and `import haxe.Exception` name the
  prelude's `Exception`. A typedef in a module that also declares functions or variables stays a typedef, so the module's
  own members win (`haxe.io.Bytes.ofString`).
- A generic class or interface with a concrete type argument is accepted where the same type with `Dynamic` is expected
  (`Box<Int>` as `Box<Dynamic>`), as in Haxe, including through a base class or an implemented interface. Ordinary
  generic classes can share code by runtime shape or specialize where a constraint or a value's layout requires it.
  A `@:generic` class specializes per layout: `Int`, `Float`, `Bool`, `Int64`, `Dynamic` and each struct get a class
  of their own. Plain reference arguments of an unconstrained parameter can share a specialization.
  The shared class holds its values as references only
  (`runtime.SharedReference`): on HashLink every operation on its arrays of them (a read, a write, `push`, a resize) is a
  reference array's, never one dispatching on the storage's element type, and a caller reads a value it
  returns unchecked, as the typer proved its type. A constrained parameter, or one the class's base, interfaces,
  structures, generic enums or function types take, or one it passes to another `@:generic` class that keeps it exact, is
  made for its exact argument (`GenericSpecializationPolicy.sharesReference`), and so is
  a `HashMap` a `Map` keeps its entries in (a `Map` with a `Hashable` key that has no native map). On a function `@:generic`
  changes nothing: generic functions are specialized by their arguments' runtime shapes already. As in Haxe, a `@:generic`
  class with a static field is rejected (`E1007`) where it is first made for its arguments;
  a static read through the class alone compiles. Only a whole `Dynamic` argument on the expected side widens: the other direction, differing concrete arguments,
  and `Dynamic` nested inside an argument (`Box<Array<Dynamic>>`) are still type errors.
- A call may name its callee's own type arguments, which Haxe has no syntax for: `make<String>()`,
  `MessagePack.decode<User>(bytes)`, `items.map<String>(describe)`. It
  gives all of them, and the arguments convert to them rather than refine them. A static extension or an array or map
  method takes those its receiver does not fix (`[1, 2].fold<String>("", (s, n) -> s + n)`). `<` opens type arguments only after a
  name, when its matching `>` holds only types and `(` follows. Haxe's `f(a < b, c > (d))`, two comparisons, is then a
  call of `a`, which fails to type with a note to parenthesize the comparisons.
- An enum without payloads compares by case. Comparing to a case without arguments (`error == Overflow`)
  tests the case even when the enum has other cases with payloads. Otherwise, comparing two values of a
  payload enum with `==` or `!=` requires [declared value equality](STRUCTURAL_EQUALITY.md) (`Equatable`).
  With synthesized equality, `Circle(1) == Circle(1)` is true even for separately built values. Array searches
  (`indexOf`, `contains`, `remove`) use declared equality too. A null operand equals only another null.
- Imports as in Haxe, with three stricter rules. A type that an import of a whole module or package brings in only as a side
  effect cannot silently replace a type the current package declares: using that name is `E1029`, reported at the use, and
  naming the import (`import pack.Module.Type;`) or the module's own declaration settles it. When imports give one bare
  name to different types, the most specific wins whatever their order: an import naming the type or aliasing it (`as`),
  then a whole module's types, then a package wildcard's; two at the same rank make the name `E1029` where it is used.
  Haxe lets the later import win, so sorting imports could change a name's meaning. `import pack.Module as M;` is a
  namespace: the module's types are `M.Type` and none come in by their bare names (stock Haxe rejects this form).
- `private` as in Haxe: a member written without `public` is private to its class and its subclasses (an interface's
  members, an extern class's and those of a class with `@:publicFields` are public), and `@:allow`, `@:access` and
  `@:privateAccess` grant access as Haxe does. Reaching a private field, method or constructor elsewhere is `E1030`, with
  Haxe's message (`Cannot access private field secret`, `Cannot access private constructor of Item`), and so is a `for`
  loop over a class whose `iterator()` is private. An override written without a modifier keeps the overridden method's
  visibility, and a class without a constructor of its own is constructed through its base's, as in Haxe. A private
  module-level variable is visible in its own module.
- `internal`, a Haxeon access level for what a package shares among its own modules but does not offer its users. An
  `internal` type, or an `internal` field, property, method or module-level function or variable, can be used by any code
  of the package that declares it, and nowhere else: naming it, constructing it or reaching one of its members from
  another package is `E1031`. A package is a [manifest](MANIFEST.md) package, its source roots together; a project's own
  sources are its package. Every member of an internal type is internal. A package can let named
  packages use its internals too, such as its tests built as a project of their own (`package.friends` in its
  [manifest](MANIFEST.md)); only the package itself can name them. What other packages see may not name an internal
  type either: a public declaration's supertypes and constraints, a typedef's type, an abstract's underlying and
  conversion types, an enum constructor's arguments, and its public members' types (`E1031`), since its users could not
  name what they hold. `@:allow`, `@:access` and `@:privateAccess`
  open `private`, not `internal`. Internal declarations are left out of a package's API reference (`haxeon doc`). It is
  a modifier only where one is written, so `internal` stays usable as a name, a package included.

  ```haxe
  internal class LayoutCache { ... }    // the package's own helper

  class Panel {
  	internal function invalidate():Void { ... }    // for the package's other widgets
  }
  ```
- Static members belong to the class that declares them, as in Haxe: a subclass does not inherit them, so its code names a
  base class's static through that class (`Base.count`, `Base.make()`), and `Derived.count` or a bare `count` in Derived
  does not reach it.
- Properties on an abstract, as in Haxe: `public var length(get, never):Int;` with `function get_length() return
  this.length;` is read as `stack.length` and, with `set`, written as `stack.top = 1`, `stack.top += 1` or `stack.top++`,
  from outside and from the abstract's own methods (`length`). Each access calls the accessor; `never` forbids it. An
  abstract stores nothing but its underlying value, so its variables must be such properties (`Cannot declare member
  variable in abstract`, `Member property accessors must be get/set or never`, `Method get_length required by property
  length is missing`, in Haxe's words).
- Static variables and finals on an abstract (`static var count = 0`, `static final step = 2`, `static inline var`), read and
  written through the abstract (`Counter.count`, `pack.Counter.count`) and bare in its methods. Haxe keeps them in the
  abstract's implementation class; Haxeon in a hidden class of the module (`TypeStatics`), which goes where the abstract
  is declared among the module's classes, so they initialize in Haxe's order (below), and a class whose initializers
  reach one of the abstract's statics or static methods initializes after them.
- Properties of a class, static or instance, and static properties of an abstract (`var label(get, set):String`,
  `static var count(get, set):Int`), as in Haxe: a `get`, `set` or `dynamic` side calls its accessor wherever source names
  the property (`item.label`, `Counter.count`, bare in its own class, `+=`, `++`, `x++` as a value), an instance accessor
  as a method, so an override is called; inside the accessor of that side the property of `this` is its variable (an
  `@:isVar` property's), so a read in `set_x` still calls `get_x`. A `never` side cannot be accessed, a `null` side only
  from the class and its subclasses (or `@:allow`, `@:access`), a missing accessor is reported, and so is the variable of a
  property without storage, in Haxe's words and at its places.
- Dynamic class methods (`dynamic function`) store a callable value on each object or, for a static method, on its class.
  Assigning a new function changes subsequent calls. A subclass can override an instance dynamic method.
- Variables and properties in an interface (`interface Shape { var x:Int; var area(get, never):Int; }`), as in Haxe: an
  implementing class has each, public, with an access that unifies with the interface's (each side the same, or the
  interface's `null` or `never`) and the same type, and the accessors of its `get` and `set` sides, in Haxe's words and at
  its places. An access through the interface reaches the property's accessor or, for a variable, the object's own
  variable in place, on every backend; a `null` side cannot be accessed through the interface, even inside an implementing class (Haxe allows that).
- `print(value)` and `println(value)` everywhere without an import (a Haxeon extension): any value to the standard
  output, `println` ending the line. The value converts at compile time as interpolation converts it, so `println(x)`
  prints what `println('$x')` does: a class's or abstract's `toString`, an enum's case, an array's elements, `null`.
  `Std.string(x)` is an ordinary function of a `Dynamic`, as `Sys.println` is: an abstract has no run-time type, so
  through it an abstract prints its underlying value (Haxe's typer calls the abstract's `toString` there).
  One value per call; interpolation formats several (`println('total = $total')`). A failed write is ignored, as a
  terminal print's is, and `std.io.Stdio.stdout()` is for code that handles it. A program's own `print` or `println` is
  the one its code calls.
- Default methods in an interface, which Haxe has not: a method written with a body
  (`function count():Int return drain().length;`) is a default, which a class implementing the interface has unless it
  declares or inherits the method itself, and which a subclass can `override`. A default is checked once, in the
  interface's own terms: `this` is the interface and its type parameters stand for themselves, so the body may use what
  the interface declares and nothing a class adds, its errors are reported in the interface, also where no class
  implements it, and the editor gives hover, navigation and completion inside it. What the body names is resolved where
  the interface is written. Each class runs its own copy, with the interface's type parameters as the class implements
  them. An interface extending another keeps its defaults, and redeclaring the method without a body takes the default
  away. Two different defaults of one method reaching a class are an error until the class declares the method. A
  `dynamic` interface method cannot have a default. A library's defaults are checked when a class reaches them, as its
  bodies are typed when the program reaches them.
- An assignment used as a value (`(item.label = "x")`, `(item.count += 1)`, `++item.count`, `a = b = 0`) has Haxe's
  value: the result of the setter where a property's setter stores it, else the value stored, as the target's type.
- An abstract's implicit conversions, as Haxe casts them: through the expected abstract's `from` conversions, else the
  value's abstract's `to` conversions, a `@:from` or `@:to` function before a `from` or `to` type. Where the other side
  is not an abstract (Int, Float, a class), the value meets the conversion's type as Haxe unifies it, so an Int meets a
  Float and a class its base class or interface (`var r:Root = 81` with `abstract Root(Float) from Float`); one abstract
  never converts to another through a third type.
- `(value : Type)` is Haxe's type check: the value is typed with `Type` expected (`([] : Array<Int>)`, `(null : Null<Foo>)`),
  must unify with it as an assignment does (`("a" : Int)` and `(base : Derived)` are errors), converts implicitly (an Int to a
  Float, an abstract through a `@:to` or `@:from`), and the expression has `Type`. `cast` and `cast(value, Type)` cast,
  and `value as? Type` gives null for a value of another type.
- Every function and method is typed, as in Haxe, whether or not anything calls it, so an error in one nothing calls is
  reported: an instance method or constructor of an abstract, and a generic function or method (a class's, an abstract's
  static one, a module-level one), which is typed once with its type parameters as themselves. Its code is still each
  call's specialization. There a member of a value of a type parameter is its constraints', in the order written
  (`function measure<T:Measured>(value:T) return value.measure()`, `T:Readable & Writable`), and `T has no field x` when
  none has it; `sizeof<T>`, `alignof<T>`, `offsetof`, `typeInfo<T>` and `RawPtr<T>` layouts, and the members Haxeon
  synthesizes for `T:Flags`, are left to each specialization, which checks them.
- `new Box(values)` of a generic abstract infers its type arguments as Haxe does: from the constructor's arguments, a
  parameter they leave open (`new Box([])`) from the expected type (`var box:Box<Int> = new Box([])`).
- Module-level `var`, `final` and functions, as in Haxe: the module's own code names them bare, and other modules import
  one (`import pack.Settings.hits;`) or write its full path (`pack.Settings.hits`). As an extension stock Haxe rejects, they
  can also be reached through the module's name (`Settings.hits`, `Settings.record()` with `import pack.Settings;`). When the
  module declares a class of its own name with a static of the same name, `Store.count` is that static, as in Haxe, and
  only the full path names the variable, so the extension never changes code Haxe accepts. `haxeon lint --only
  module-namespace` names each use of it, for code that must also compile with Haxe.
- Haxe-compatible `Sys` operations through the stable runtime ABI
- Named arguments (a Haxeon extension, so stock Haxe rejects them): after its positional arguments, a call to a declared
  function, method, constructor, static extension or enum constructor may name the parameters it passes, in the order they
  are declared: `area(2, scale: 10)`, `new Box("x", count: 4)`, `Rect(3, label: "r")`. A parameter skipped before a named
  one must be optional and takes its default (for an overridden method, the overriding method's own); trailing ones are
  omitted as without names. Arguments are evaluated in the order written. An unknown name, a name given twice or out of
  order, a positional argument after a named one, a skipped required parameter, a named rest parameter or a named argument
  to a function value is an error. A parameter's name is part of its function's signature. `name:` alone passes the
  variable of that name (`area(2, scale:)` is `area(2, scale: scale)`); `haxeon lint` reports `name: name` (rule
  `redundant-argument-name`) and `--fix` shortens it.
- A struct that declares no constructor gets a memberwise one (a Haxeon extension): a parameter per stored field, in
  declaration order, defaulting to the field's initializer, so `new Size(4)`, `new Size(w: 4, h: 2)` and, with every
  field initialized, `new Size()` work. An initializer that is not a literal (`[]`, `new Point(1.0)`) is evaluated per
  construction; a field without one is a required parameter (`new S()` no longer leaves such fields zero). Its fields
  need type annotations; annotation and native-layout structs keep the zero-initializing constructor. It also has `with`: `size.with(h: 3)` is a copy with the named fields
  replaced, the receiver evaluated once; `with(label: null)` sets the field to null.
- `value with { field: replacement }` is a copy of a struct or of an anonymous structure with those fields replaced (a
  Haxeon extension): `size with {h: 3}`, `settings with {theme: settings.theme with {dark: true}}`. The value is
  evaluated once, before the replacements, which run as written; the original is unchanged and an absent optional field
  stays absent. A struct's `final` fields can be replaced. Classes, `Dynamic` and nullable values are rejected, as are
  unknown and duplicate fields. `with` is a keyword only between a value and `{`, so it stays usable as a name.
- Object initializers assign writable fields after construction: `new Button("Save") { disabled = true, tooltip = "Save file" }`
  or `new Config { port = 8080 }`. Unlike named arguments, these use `=` and can specify fields in any order.
  Assignments run left to right and call property setters.
- Rest parameters, as in Haxe: the last argument of a function, method, constructor, local function or static extension
  may be `...values:T`, a `haxe.Rest<T>` (`values[i]`, `values.length`, `for (value in values)`, `toArray()`, `append`,
  `prepend`, `haxe.Rest.of(array)`). A call passes the arguments from its position on one by one (`sum(1, 2, 3)`, `sum()`),
  or spreads an array (`sum(...numbers)`, which the rest then shares, as on Haxe's targets); a generic rest infers its type
  from them. On HashLink and Wasm the rest is the array itself. A function type writes one as Haxe does, `(...Int)->Int`
  or `(...values:Int)->Int`, which is `haxe.Rest<Int> -> Int`: a call through such a value packs its arguments too.
- A `Dynamic` value where a Bool is needed (`if (json.ok)`, `!json.ok`, `json.ok && ready`, a loop or comprehension
  condition) reads as a Bool, as on HashLink: null is false.
- Indexing a `Dynamic` value (`json.items[0]`, `value[i] = v`, `value[i] += 1`, `value[i]++`), as Haxe does on HashLink:
  the index is an Int, a read gives the element of the array the value holds as Dynamic, or null past its end, and a
  write stores there; a write needs an index inside the array, as on a typed array. A null value is a null access, and a
  negative index or a value that holds no array fails. `value.length` of an array is its length. As on HashLink, what a
  write can store is the array's: an array literal written where Dynamic is expected (`var a:Dynamic = [1, 2]`) is an
  `Array<Dynamic>`, as Haxe types it, so any value can be stored; a typed array behind Dynamic keeps its element type, so a
  value of another type fails ("Can't cast String to i32" on both).
- Static extensions, as in Haxe 4.3.7: `using pack.Tools;` (a module, whose types and module-level functions it brings, or
  one type, `using pack.Tools.Extra;`) and `@:using(pack.Tools)` on a class, enum or abstract make `value.name(arguments)`
  call `Tools.name(value, arguments)` where the value's type has no member `name`. The order is Haxe's: the value's own
  members, a built-in type's methods included (an array's `fold`, a string's `trim`), then its type's `@:using` (a class's, then its base class's and interfaces'), then the module's `using`, the last
  first; within a module the last type first and its module-level functions last. A static is passed over when it is
  private to the calling code, `@:noUsing`, or its first argument does not take the value (an abstract's conversions count;
  a `Dynamic` value meets only `Dynamic`). Generic extensions infer from the value (`using Lambda`, `StringTools`), a
  `Null<T>` value is passed as it is where the first argument takes null. A value of a type parameter takes the extensions
  of its constraints (`value.describe()` for `T:Shape`), and `@:using` on a typedef applies to values of the type it names
  (a non-generic typedef; Haxeon types a value by the named type, so it applies to every value of that type, where Haxe
  applies it only to values written with the typedef). An extension read as a value is the extension bound to the value,
  evaluated once there (`var trim = text.trim;`, `var add = n.add;`), as in Haxe; a generic one whose other type parameters
  the value does not fix (`[1, 2].map`) is `E1003` (`using-extension-value-open`). Last come Haxe's global extensions of an
  enum value, `haxe.EnumTools.EnumValueTools` (below), which apply without a `using`.
- Haxe's `EnumValueTools` provide extensions of every enum value: `getName()`, `getParameters()`, `getIndex()` and
  `equals(other)`, tried after the value's own `@:using` and its module's `using`, as in Haxe (a `using haxe.EnumTools`
  puts them at its place in the module's list). They are also callable as `EnumValueTools.getName(value)`.
- A class or enum name can be a value: `var c:Class<Child> = Child;`, `var e:Enum<Color> = Color;`.
  Both convert to `TypeValue<T>`, which also represents types such as `Int`. A held type has a `name` and
  tests values with `isInstance(value)`. A `TypeValue<T>` or `Class<T>` also has `downcast(value):Null<T>`;
  `c.isExactInstance(value)` excludes subclasses. Held types are `Equatable` and `Hashable`, so they can be the keys of a
  `Map` or `HashMap` (`Map<TypeValue<Dynamic>, String>`) and fields of a `Hashable` struct. Two are equal when they are the
  same declaration, whatever its type arguments: `Box<Int>` and `Box<String>` have the one held type `Box`. A type
  parameter is not a value, so a map from types to values takes the type as an argument:
  `function get<T>(type:Class<T>):Null<T>` is called as `extensions.get(Audio)`.
- `Type.getClass`, `Type.getEnum` and `Type.typeof` inspect a value at run time. `Type.resolveClass` and
  `Type.resolveEnum` look up a path among the program's declarations and standard library declarations
  retained for lookup, returning null if absent. `Type.getClassName`, `getSuperClass`, `getInstanceFields`,
  `getClassFields`, `getEnumName` and `getEnumConstructs` accept held types too.
- `Type.enumIndex`, `Type.enumConstructor` and `Type.enumParameters` read an enum's case index, name and
  arguments (a new `Array<Dynamic>`). They also work on `EnumValue` and `Dynamic`, throwing if the value
  is not an enum value. `Type.enumEq` compares cases and arguments recursively. Every enum value converts
  to `EnumValue`, also usable as a bound (`T:EnumValue`).
- `Type.createInstance(c, args)` calls the constructor. With a named class and an array literal the compiler
  checks the construction as for `new`. With a held class it converts arguments from `Dynamic` at run time.
  `Type.createEmptyInstance` skips the constructor and initializers; strict checking rejects a named class
  with stored fields that have no natural default, including inherited fields.
- `Type.createEnumIndex(e, index, params)` and `Type.createEnum(e, name, params)` construct a case by index or
  name; omit `params` for a case without arguments. `Type.allEnums(e)` returns the cases without arguments
  in declaration order. With `using haxe.EnumTools;` these are also `e.createByIndex`, `e.createByName` and
  `e.createAll`. Constructing a held generic class or enum uses `Dynamic` type arguments.

Inherited methods share a virtual slot by name. A subclass cannot reuse that name with incompatible
parameters or a result type that breaks the inherited contract, or explicitly make a public method private.
Use a different name for an unrelated helper. Compatible overrides may omit an explicit visibility modifier
and inherit the base method's visibility. These checks also apply after an incremental base-class edit.

String addition, equality, `.length`, `indexOf`, and `substring` use the
compiler-owned runtime ABI. Arrays support checked indexing, `.length`, `copy`,
`concat`, `slice`, `indexOf`, `exists`, `push`, and `pop`. Capacity-aware array growth
preserves object identity so aliases and fields continue to observe the same
array. `exists(predicate)` short-circuits at the first match and evaluates its receiver and predicate once.

Converting `Dynamic` to an anonymous structure is a retype, as in Haxe: there is no check and no copy. The
result is the same object, so it compares equal by identity and writes through it are visible through every
alias, nested records and arrays of records included. A field access reads the structure's own record in
place; any other object, such as a dynamic object from `Json.parse` or a record of another shape, is read and
written by field name. A field the object lacks reads as its type's default (`0`, `false` or `null`); a field
that holds a value of another type throws a `RuntimeError` of kind `InvalidCast`, and reading a field of a null
structure throws one of kind `NullAccess`. A field written by name, through `Dynamic` or `Reflect.setField`, takes
what a cast to its type takes: an array of other elements, or a function of another arity, throws, and a nullable field
takes `null`. An instance of a generic class knows the element types its type arguments give its `Array<T>` fields, so
`Box<Int>` refuses an `Array<Float>` too. What its layout does not say is checked where it is read instead: a field of type
`T`, an array in a `final` field, and every field of an instance made where `T` is not known (code one compilation of a
generic function shares between types, `Type.createEmptyInstance`). These conversions, dynamic object literals, and field reflection
are tested on HashLink, Wasm32, and Wasm GC.

A structure, class instance or interface value stands for a structure as Haxe's unification allows, and the result is
always the same object, never a copy:

- Width: a structure with more fields stands for one with fewer, `var` fields included. Writes through either type are
  seen through the other, `==` compares the object, and `Reflect.fields` and `trace` show all of its fields.
- Depth: a `final` field converts as its type does (`Int` to `Float`, a subclass to its base class); a `var` field
  keeps its type exactly, so `{a:Int}` does not stand for `{a:Float}`. `var` and `final` never convert into each other;
  a `var` field stands for a read-only `(default, null)` or `(default, never)` field. Optional and required fields
  stand for each other; a field the object lacks reads as its type's default.
- A declared structure lacks no field of the target, even an optional one (`{b:Int}` to `{b:Int, ?a:Int}` is an
  error); an object literal's own structure gains it.
- `Array<{a:Int, b:Int}>` stands for `Array<{a:Int}>`; function types take their arguments contravariantly and their
  results covariantly.
- An array literal or a conditional whose object literals differ takes the fields they share, in either order.
- A class or interface stands for a structure through its public variables, properties (including `(get, never)`,
  `(get, set)`, `(default, set)`, `(get, default)`, `(never, set)`, `(null, set)` and `(dynamic, dynamic)` accessors),
  inherited ones included, and its methods, which stand only for `function` fields (`Field f is method but should be
  var` otherwise). Each side's access unifies as in Haxe (`null` or `never` on the target accepts anything; otherwise
  `default` matches `default`, and `get`/`set`/`dynamic` match on their side, so a `(get, set)` property still does not
  stand for a plain `var` field). Readable-only accessor fields (`(get, never)`, `(get, null)`) are covariant,
  writable-only ones (`(never, set)`, `(null, set)`) are contravariant, and readable-and-writable ones (`(get, set)`,
  `(get, default)`, `(default, set)`) are invariant. A private field is an error, as in Haxe.
- An optional field that holds null is absent, as an optional field a literal never wrote is in Haxe: after
  `var p:{a:Int, ?b:Int} = {a: 1};`, `Reflect.fields(p)` is `["a"]`, `Reflect.hasField(p, "b")` is false, and `Std.string`,
  string interpolation, `trace` and `haxe.Json.stringify` leave `b` out (`{a : 1}`). Once written, zero and `false` included,
  it is listed and printed. A required field that holds null is listed, and so is a class's variable, also through a
  structure that makes it optional. A structure prints its fields in name order.

On HashLink, an in-capacity typed array push and in-range `Bytes.get`/`set` use inline instructions. Growth and
out-of-range byte access use the existing runtime functions. Reference pushes retain the managed write barrier.

`haxe.io.Bytes` is the same type as [`std.bytes.Bytes`](BYTES.md). Out-of-range reads and writes, including
`sub` and `getString`, throw an `Exception`. A failed write leaves the bytes unchanged.

`sys.io.File` supports `read`, `write`, `append` and `update` as well as whole-file operations. Streams use
binary mode even when `binary` is false. On Wasm these files are in the session's in-memory filesystem.

HashLink strings use HashLink's standard `String` object layout: zero
terminated UTF-16 data plus its length in code units, so `.length` and
`charCodeAt` take constant time. Haxeon rejects NUL code units when creating a
`String` from a character code or byte buffer, and rejects NUL in compiled
string constants. Use `Bytes` for binary data.

Hosts may register typed HashLink natives with `Compiler.registerNative()`
before the first build. Registrations then freeze so the native-table layout
cannot silently change beneath a live module.

Unsupported ABI combinations produce explicit typed diagnostics instead of
silently falling back to dynamic behavior.

## Null safety

- **Package defaults.** A Haxeon [manifest](MANIFEST.md#null-safety) checks the package's own sources in
  `"strict"` mode unless `nullSafety` says otherwise. `"strict-threaded"` also prevents narrowing of mutable
  fields. `"off"` leaves checking to source metadata for legacy Haxe/Haxelib packages. A Haxe-style command line has no
  package rule by default. It accepts `--macro nullSafety("pack", Strict)`, recursive by default. An omitted mode or
  `Loose` means `Strict`.
- **Source settings.** Use `@:nullSafety(Strict)` or `@:nullSafety(StrictThreaded)` on a class, abstract,
  field, method or module-level function. Bare `@:nullSafety` and legacy `@:nullSafety(Loose)` both mean
  `Strict`. `@:nullSafety(Off)` disables checking in its scope, including on an expression or statement.
  The standard library is checked only by rules naming it or its own metadata.
- **What it reports** (`E1005`): a `Null<T>` or `null` the flow facts do not prove present where a type
  that does not take null is expected (an assignment or declaration, an argument that is
  not optional, a return, an array item, a field's initial value, a typed `cast` or `(value : Type)`); a `Null<T>` inside a type
  where the expected one has none (`Array<Null<String>>` as `Array<String>`, a function that takes `String` as one that takes
  `Null<String>`); a field read, write or method call through a nullable; a call of a nullable function; an array access on a
  nullable or with a nullable index; arithmetic, an ordering, `!` or `-` on a nullable; a nullable condition; iterating or
  throwing a nullable; concatenating two nullable strings. `??` and a checked value are fine. In a checked class, a static
  needs an initial value and an instance field one or an assignment in the constructor, which may not use `this`, call a
  method or read an unassigned field before every one is assigned (Haxe's simple flow: statements in order, both branches
  of an `if` with an `else`).
- **Narrowing.** A null check, an early return or throw, `while`, `&&` and `||` can prove a value present.
  In `Strict` a call that could change a field invalidates its narrowing. In `StrictThreaded` only `final`
  fields narrow. Read a mutable field into a local before checking it if you need the same value across calls.
- **Runtime checks.** In enforced strict code, converting `Dynamic` to a concrete type without a natural
  default rejects null at run time. An implicit conversion also warns (`W1009`, `dynamic-non-null`). An
  implicit conversion to a bare type parameter is an error: use `Null<T>` and check the value first.
  Unchecked code passing a non-nullable reference argument into a strict function or writing a non-nullable
  reference field of a strict class can also trigger a runtime null check.
- **Safe navigation.** `a?.b`, `a?.f(args)` and `a?.b?.c` evaluate each receiver once. A null receiver
  skips the access, including evaluation of call arguments, and gives null. Use `a?.b ?? fallback` to
  supply a default.

Where Haxeon differs from Haxe's checker:

- Haxeon narrows more, so it accepts code Haxe rejects: `map.exists(k)` makes `map.get(k)` and `map[k]` present, a type test
  narrows, a pure call keeps a field's narrowing in `Strict`, and Haxe's checker misses a null test that is not the first
  operand of a chain of `||` (`a || b == null || b.f`), which Haxeon reads.
- A lambda passed to a borrowed parameter is taken to run during the call; one passed to an escaping parameter
  is checked as an escaping closure: `Strict` does not trust outer narrowing of a captured `var`, and keeps that of a
  `final` local, and of a parameter, loop variable or pattern binding nothing writes (outside `async` functions). A local a closure assigns keeps losing its narrowing at calls that may run the closure, where Haxe's `Strict`
  never narrows it again.
- `Std.downcast` is `Null<T>` in Haxeon, where Haxe types it `T`, so its result needs a check.
- A null field of an object literal and a null branch of a `switch` or `? :` are reported at that value, where Haxe points at
  the declaration that takes them.
- `@:nullSafety(Off)` on a local's declaration leaves that declaration unchecked, but not the local's later assignments.

## Not yet supported

- An arrow lambda's rest parameter (`(...values:Int) -> values.length`), which Haxe also rejects.
- In the standard library: `haxe.ds.List`, `haxe.ds.Vector`, `Lambda.list` (it returns a `haxe.ds.List`), the file handles of `sys.io.File.read` and
  `write` (`getContent` and `saveContent` work), and the `Type` API on a class or enum held as a value (`typeof`, `getClass`,
  `getSuperClass`, `resolveClass`), with Haxe's `EnumValue` type: it needs class and enum values (`Class<T>`, `Enum<T>`), which Haxeon
  does not have yet.
- Operator overloading on abstracts (`@:op(A + B)`, `@:op(-A)`, `@:op(A += B)`): an abstract's `@:op` functions are not
  used for its operators, so a vector, unit or matrix type is written with methods (`a.add(b)`). It
  waits for demand from ported code or the packages' math types; `std` takes spans of time as `Float` seconds meanwhile.
- `@:structInit` classes: an object literal where such a class is expected (`var style:LayoutStyle = {childGap: 12};`)
  is a type mismatch; use object initializers (`new LayoutStyle {childGap = 12}`) or named arguments + struct
  memberwise initializers instead.
- A method whose return type would be inferred from `++field` (`function next() return ++i;`): `E1020`. Declare the
  return type.
- A generic call whose type argument is a type variable something after the call still fixes (`var values = [];
  Lambda.count(values); values.push(1);`): `E1003`. Haxeon names and types a generic call's specialization when it types the
  call, so it cannot follow a variable fixed later; one that only the argument's own value carries (`Lambda.empty([])`) is
  Dynamic, as in Haxe.
- Reading a field of a value whose type is a type variable nothing has fixed yet (`items.length`). Haxe accepts it.
  Haxeon support for this case is unverified.

Stricter than Haxe:

- References are null-safe: a field of a `Null<T>` is read only where a null check proves it present (`E1005`), and a
  `Null<F>` function is not called. Haxe reads through and throws "Null access" when the program runs. In a body the null-safety
  checker checks (above), these are its findings instead.
- A statement after a `try` whose every branch returns is accepted, as in Haxe, with the warning `W1007`; other unreachable
  statements are `E1012`.
- A duplicate switch case is `E1020` ("Duplicate switch case"); Haxe warns that the case is unused and compiles.
- Two parameters of one function or lambda with the same name are `E1001` ("Duplicate parameter"); Haxe lets the last
  one win. Declaring a local again in the same block is allowed, as in Haxe: the later declaration shadows
  the earlier for the code after it
  (`local-redeclared-same-block`).
- Reading or writing a typed `Array` at a negative index or at or past its length throws a `RuntimeError`
  of kind `IndexOutOfBounds` on every backend. To return null for a missing element, write
  `i >= 0 && i < a.length ? a[i] : null`. Append with `push`, grow with `resize(length, fill)` and
  shrink with `truncate(length)`. Even when shrinking, `resize(length)` without a fill requires an element
  type with a natural default (such as zero for numbers or null for `Null<T>`).

Different from Haxe on purpose:

- An optional structure field explicitly set to null (`p.b = null`) is absent to reflection and printing, as one never
  written is. Haxe lists and prints a field once it was written, null or not; telling the two apart would cost a flag per
  optional field, set on every write, for reflection alone.

- The file invoked by `haxeon script.hx` or `haxeon run script.hx` can use top-level statements as an implicit
  `main`. This applies only to the script file. Imported modules and project sources use the ordinary Haxe
  module grammar.

- `haxe.crypto.Sha256.encode` gives the SHA-256 of the string's UTF-8 bytes. Haxe's hashes those bytes but pads them
  with the string's UTF-16 length, so for a string beyond ASCII its digest is not the SHA-256 (Haxe 4.3.7 on HashLink:
  `encode("é")` is `b2207512...`, not `4a99557e...`). `Sha256.make(Bytes.ofString(s))` is the SHA-256 in both, so code
  that must agree with stock Haxe hashes the bytes (`sha256-string-digests`).

An unannotated field's type is its initializer's, and an unannotated function's result and arguments are what its body
gives them, typed when something first needs them, as in Haxe: the first value `return` fixes the result, later ones must
match it, `return null` first makes it nullable, and no value return makes it `Void`. Where Haxe would let a later use in
another function fix such a type, Haxe's result depends on the order it types functions in, so Haxeon asks for an
annotation instead (`E1002`):

- A type the initializer leaves open: `static var e = [];`, `static var m = new Map();`, `static var n = null;`
  (`Cannot infer the type of field "C.e": nothing in its initializer fixes ...; annotate the field's type`).
- A type a function's body leaves open: a lone `return null` (`Cannot infer the return type of function "C.f": nothing in
  its body fixes the type of the null it returns; annotate it`), or an argument only its callers fix, `function g(x) {}`
  called as `g(1)` (`Cannot infer the type of argument "x" of function "C.g": nothing in its body fixes it; annotate it`).
  Haxe takes the first caller's type.
- Declarations that need each other's type: fields (`static var a = b + 1; static var b = a + 1;`), functions
  (`function c() return d() + 1; function d() return c();`), or a field and a function. Haxe types them as `Dynamic` or,
  when one of them fixes the type, as that type. The error is on the first of them in declaration order and names the
  others; annotating one of them is enough. A function that calls itself is typed as in Haxe.
- An empty object literal with no structure expected, `var rows = {};`, is a dynamic object: `Reflect.setField` adds
  fields to it, as on HashLink, and its type is `Dynamic`, where Haxe types it `{}`. Passed where a structure with optional
  fields is expected, it is converted to a new record rather than gaining the fields in place.
- An object literal's structure gains optional fields only while the function or initializer that wrote it is typed.
  A literal held by an unannotated field and used elsewhere as a structure
  with more optional fields, `static var config = {name: "x"};` read as `{name:String, ?debug:Bool}`, is an error:
  `{name : String} has no field debug; the structure comes from a literal in "Main.config", which closed its type;
  annotate the type of field "Main.config"`. Haxe keeps the field's structure open, so which use adds a field depends on
  the order it types functions in. A literal returned by an unannotated function gets the same message (`annotate the
  result of ...`); Haxe rejects that one too.
- A field of a value struct or a native value record without a type (`E1022`): its type is part of the layout.
- In a generic class, an initializer whose type the class's type parameters cannot express (a structure mentioning one):
  the class's initializers are compiled with the parameters erased, so the type is read from typing it with them.

Code that relies on the defaults on purpose silences `W1001` per project (`[warnings] null-default = "off"`, MANIFEST.md) or
per declaration (`@:noWarning("null-default")`).

## C header import

Haxeon imports C headers, and a small subset of C++, into checked interfaces with generated Haxe modules, and calls them
through its own ordinary-C bridge, separate from HashLink's `@:hlNative` convention. See
[C and C++ header import](C_HEADER_FFI.md).

The native-memory model keeps GC-managed Haxe objects separate from fixed-layout
native records. See [native values and memory](NATIVE_MEMORY.md) for the
representation contract and implementation sequence. The frontend recognizes
`@:value @:repr("C")` records, shares ABI layout rules with HXI, and folds
`sizeof`, `alignof`, and `offsetof` queries to constants. HashLink now lowers
typed `RawPtr<T>` memory operations to SSA loads, stores, and offsets, and the
Haxeon `NativeArena` provides stable bump-allocated native blocks.

## Source-declared HashLink bindings

Target functions can be declared without a Haxe body by combining `extern`
with `@:hlNative`:

```haxe
@:hlNative("std", "sys_time")
extern function nativeTime():Float;
```

The two metadata arguments are the HashLink library and exported symbol.
Bindings participate in normal name and type checking, but emit only a native
table entry. Missing, duplicate, non-string, or malformed bindings are compile
errors. Static methods on `extern class` and static or instance methods on
`extern abstract` use the same form; an instance abstract method passes its
underlying representation as native argument zero. So does an `extern` method
without a body in a class or abstract that is not extern itself
(`@:hlNative("std", "math_sqrt") static extern function sqrt(v:Float):Float;`),
which Haxe leaves unimplemented on HashLink. A function with `@:hlNative` and a
body is the native too, as Haxe compiles it on HashLink: the body is typed (its
errors are reported) but never runs. That holds for a class's static method, a
module-level function and an abstract's static or instance method; a class's
instance method is not supported (`E1021`; Haxe leaves it null). Haxeon binds
`@:hlNative` on Wasm as well, as it binds an extern's (the Wasm runtime
provides `haxeon_runtime`'s natives), so the body is not a Wasm fallback: code
that needs one there selects it with `#if wasm`. `@:cNative` still binds only
an extern function (`E1021` names a body, which would run instead).

An `extern` function without a body or a native binding is a compiler
intrinsic: the standard library declares it (`Diff.copy`, `Hashing.hash`,
`MessagePack.decode`, ...) for its signature and documentation, and the
compiler expands each call. The compiler lists its intrinsics by qualified name
(`compiler.core.StdlibNames`), so no other declaration is one: elsewhere an
`extern` without a binding is still an error. An intrinsic declared with a body
is an error (`E1021`), as is an intrinsic used as a function value, which has
nothing to refer to (`E1009`): call it in a lambda.

An extern class or abstract can provide a default library for all its methods.
The method name is used as the native symbol unless the method carries its own
two-argument `@:hlNative` binding:

```haxe
@:hlNative("platform")
extern class Native {
    public static function poll():Int;

    @:hlNative("override", "renamed")
    public static function draw():Void;
}
```

An extern abstract can declare its HashLink storage independently of its source
identity:

```haxe
@:hlType("bytes")
extern abstract Bytes(Dynamic) {}

@:hlType("nativeAbstract")
extern abstract Abstract<T>(Dynamic) {}
```

The supported representations are currently `bytes` and `nativeAbstract`.
Tagged types such as `hl.Abstract<"realtime_module">` use the latter and retain
the quoted tag as part of their ABI identity. These target declarations live
under `stdlib/runtime` and `stdlib/compat/hl`; unsupported representation names are diagnosed rather than
silently lowered as ordinary objects.


## Compile-time text embedding

`Embed.text("shaders/maze.vert.glsl")` produces a `String` constant containing a
UTF-8 file. The argument must be a literal relative path, resolved from the
source file that contains the call. A missing or unreadable file or invalid
UTF-8 produces a diagnostic at the call site. The compiler records the file as
a build input, so changing it invalidates the next build. The running program
does not need the original file.
