# Error codes

A diagnostic names the file, line, and column where the compiler found a problem.
The line and column start at one. In `error[E1002]`, `error` is the severity and
`E1002` is the code. Warnings use the same layout with `warning[Wxxxx]`.

```text
src/Main.hx:3:19: error[E1002]: Type mismatch for local "count": expected Int, got String
```

Use the code to find the entry below, then read the message for the details of
your case. Several codes cover a group of related checks. The caret in the full
format points to the affected source, and some diagnostics include a suggested
fix or further details.

`haxeon build` and `haxeon check` use `--diagnostic-format=full` by default.
Use `--diagnostic-format=short` for one line per diagnostic, in the form
`Main.hx:3:19: E1002: message`, with paths relative to the source root.
See the [CLI reference](CLI.md) for build and check options.

A warning can be turned off or made an error, per package or for one build: see
[Warnings](MANIFEST.md#warnings) and `@:noWarning`.

| Code | Title | Code | Title |
| --- | --- | --- | --- |
| [E0000](#e0000-editor-request-failed) | Editor request failed | [E1025](#e1025-invalid-or-missing-conformance) | Invalid or missing conformance |
| [E0001](#e0001-invalid-source-token) | Invalid source token | [E1026](#e1026-read-only-binding-or-field) | Read-only binding or field |
| [E0002](#e0002-invalid-source-syntax) | Invalid source syntax | [E1027](#e1027-writable-value-storage-required) | Writable value storage required |
| [E1000](#e1000-conflicting-declarations) | Conflicting declarations | [E1028](#e1028-generic-specialization-is-too-complex) | Generic specialization is too complex |
| [E1001](#e1001-duplicate-parameter-or-object-field) | Duplicate parameter or object field | [E1029](#e1029-ambiguous-imported-name) | Ambiguous imported name |
| [E1002](#e1002-invalid-assignment-or-binding) | Invalid assignment or binding | [E1030](#e1030-inaccessible-member) | Inaccessible member |
| [E1003](#e1003-unsatisfied-type-requirement) | Unsatisfied type requirement | [E1031](#e1031-internal-declaration-used-or-exposed-outside-its-package) | Internal declaration used/exposed outside package |
| [E1004](#e1004-condition-must-be-bool) | Condition must be Bool | [E1032](#e1032-public-declaration-without-a-doc-comment) | Public declaration without a doc comment |
| [E1005](#e1005-invalid-name-or-member-access) | Invalid name or member access | [E1033](#e1033-must-use-value-dropped) | Must-use value dropped |
| [E1006](#e1006-invalid-function-completion) | Invalid function completion | [E1034](#e1034-closure-parameter-escapes) | Closure parameter escapes |
| [E1007](#e1007-invalid-declaration-or-modifier) | Invalid declaration or modifier | [E1035](#e1035-array-grown-without-a-value) | Array grown without a value |
| [E1008](#e1008-invalid-call-or-arguments) | Invalid call or arguments | [E1036](#e1036-scoped-span-escapes) | Scoped span escapes |
| [E1009](#e1009-invalid-argument-or-conversion) | Invalid argument or conversion | [E1037](#e1037-borrowed-view-escapes) | Borrowed view escapes |
| [E1010](#e1010-invalid-operator-operands-or-string-conversion) | Invalid operator operands or string conversion | [E1038](#e1038-allocation-in-a-nogc-function) | Allocation in a `@:noGc` function |
| [E1011](#e1011-invalid-logical-operation-or-comparison) | Invalid logical operation or comparison | [E1039](#e1039-unsafe-region-required) | Unsafe region required |
| [E1012](#e1012-unreachable-statement) | Unreachable statement | [E2001](#e2001-missing-module-or-type) | Missing module or type |
| [E1013](#e1013-unsupported-mutable-capture) | Unsupported mutable capture | [E3001](#e3001-invalid-hxi-declaration) | Invalid HXI declaration |
| [E1014](#e1014-invalid-index-or-iteration) | Invalid index or iteration | [E4001](#e4001-shader-compilation-failed) | Shader compilation failed |
| [E1015](#e1015-array-value-required) | Array value required | [E9001](#e9001-internal-map-analysis-error) | Internal map analysis error |
| [E1016](#e1016-unsupported-runtime-operation) | Unsupported runtime operation | [W1001](#w1001-implicit-default-for-null) | Implicit default for null |
| [E1017](#e1017-loop-control-outside-a-loop) | Loop control outside a loop | [W1002](#w1002-static-initialization-cycle) | Static initialization cycle |
| [E1018](#e1018-invalid-increment-target) | Invalid increment target | [W1004](#w1004-change-to-a-struct-value-is-lost) | Change to a struct value is lost |
| [E1019](#e1019-invalid-pattern-or-deferred-control-flow) | Invalid pattern or deferred control flow | [W1005](#w1005-unused-local) | Unused local |
| [E1020](#e1020-invalid-lookup-or-declaration) | Invalid lookup or declaration | [W1006](#w1006-unused-private-declaration) | Unused private declaration |
| [E1021](#e1021-incomplete-switch-invalid-throw-or-invalid-extern) | Incomplete switch, invalid throw, or invalid extern | [W1007](#w1007-unreachable-statement-after-a-try) | Unreachable statement after a try |
| [E1022](#e1022-invalid-native-layout-or-catch-clause) | Invalid native layout or catch clause | [W1008](#w1008-local-hides-a-built-in-type) | Local hides a built-in type |
| [E1023](#e1023-value-may-be-uninitialized) | Value may be uninitialized | [W1009](#w1009-dynamic-to-a-type-that-is-not-nullable) | Dynamic to a type that is not nullable |
| [E1024](#e1024-invalid-annotation-schema-or-field-write) | Invalid annotation, schema, or field write | [W1010](#w1010-throwing-a-value-that-is-not-an-exception) | Throwing a value that is not an Exception |
| | | [W1011](#w1011-catching-dynamic) | Catching Dynamic |
| | | [W4001](#w4001-shader-compilation-warning) | Shader compilation warning |

## E0000: Editor request failed

The editor service could not read or handle a request. Check that the editor integration sends valid JSON with a method name. For a valid request, the message gives the underlying failure.

## E0001: Invalid source token

This umbrella code covers characters, literals, and comments that cannot be read as Haxe tokens. Check quotes, escape sequences, comment delimiters, and numeric digits or separators near the reported location.

## E0002: Invalid source syntax

This umbrella code covers malformed Haxe syntax, conditional compilation, and embedded text. Check the expected syntax or directive, or confirm that the path passed to Embed.text names a readable UTF-8 file.

## E1000: Conflicting declarations

A declaration conflicts with another declaration, a generated member, or a registered native. Rename or remove the conflicting declaration. For generated members, check which names the conformance reserves.

## E1001: Duplicate parameter or object field

A parameter list or object literal repeats a name. Give the parameters distinct names or supply each field once.

## E1002: Invalid assignment or binding

This umbrella code covers incompatible initializers and assignments, invalid properties and constants, and scoped bindings used outside their allowed lifetime. Match the expected type, fix the declaration, or keep the scoped value inside its scope as indicated by the message.

```haxe
class Main {
	static function main():Void {
		var count:Int = "three";
	}
}
```

## E1003: Unsatisfied type requirement

This umbrella code covers return and function type mismatches, failed inference and generic constraints, and incompatible branches or declarations. Match the types shown in the message or add an explicit type where inference lacks enough information.

```haxe
class Main {
	static function main():Int {
		return "three";
	}
}
```

## E1004: Condition must be Bool

An if, while, do-while, or comprehension condition must be a Bool. Use a comparison or another expression that produces true or false.

## E1005: Invalid name or member access

This umbrella code covers unresolved names, invalid member or property access, and null-safety errors. Check the name and receiver type, and handle a nullable value before using it where a non-null value is required.

## E1006: Invalid function completion

The function can finish without providing its required result, or a function marked `@:noReturn` can return or finish without throwing. Make every reachable path agree with the declared result or control-flow contract. An override or implementation must also preserve the contract.

## E1007: Invalid declaration or modifier

This umbrella code covers declaration and modifier rules, including interface implementation, abstract conversions, properties, and inline closures. It also covers calls to values that are not callable. Check the specific declaration, accessor, or method signature named in the message.

```haxe
interface Step {
	function step():Int;
}

class Counter implements Step {}

class Main {
	static function main():Void {}
}
```

## E1008: Invalid call or arguments

This umbrella code covers incorrect argument counts or names and invalid use of compiler-provided operations. Check the callee, its signature, and any restrictions on the operation.

```haxe
class Main {
	static function main():Void {
		printCount();
	}

	static function printCount(count:Int):Void {}
}
```

## E1009: Invalid argument or conversion

This umbrella code covers incompatible argument and value types and invalid operands to casts, reflection, and other typed operations. Supply a value of the required type or use an explicit supported conversion.

```haxe
class Main {
	static function main():Void {
		printCount("three");
	}

	static function printCount(count:Int):Void {}
}
```

## E1010: Invalid operator operands or string conversion

This umbrella code covers arithmetic, bitwise and abstract operators, and string conversion. Use compatible operands, resolve the ambiguous overload, or convert the value explicitly.

```haxe
class Main {
	static function main():Void {
		var result = true - 1;
	}
}
```

## E1011: Invalid logical operation or comparison

A logical operand or conditional expression needs a Bool, or comparison operands or an abstract comparison result have incompatible types. Use Bool for conditions and logical operators and compare compatible values.

## E1012: Unreachable statement

An earlier statement always leaves the current control-flow path. Remove the unreachable statement or move it before the return, throw, or other exit.

## E1013: Unsupported mutable capture

A write to a captured local would require a mutable capture cell in a context that does not support one. Move the write outside the closure or store the mutable state in a shared object.

## E1014: Invalid index or iteration

This umbrella code covers invalid index expressions and values that lack the required iteration methods. Use the right index type or give the loop a supported iterable, iterator, or map.

## E1015: Array value required

The indexed value must be an array at this use. Check the receiver and its inferred or declared type.

## E1016: Unsupported runtime operation

This umbrella code covers operations the runtime or compiler does not currently support, including some collection element types and generic calls through super. Use a supported type or call form.

## E1017: Loop control outside a loop

A break or continue statement must be inside a loop. Move it into the loop it acts on or use the appropriate control flow for the surrounding code.

## E1018: Invalid increment target

Increment or decrement needs a writable numeric target. Use a mutable numeric variable or a supported numeric field or element.

## E1019: Invalid pattern or deferred control flow

This umbrella code mainly covers switch and match patterns that have the wrong shape, type, or bindings. It also covers control flow that tries to exit a deferred statement. Match the subject and bind each name consistently, or move the exit outside the deferred work.

```haxe
class Main {
	static function main():Void {
		defer {
			return;
		}
	}
}
```

## E1020: Invalid lookup or declaration

This umbrella code covers unresolved types, imports and inheritance, malformed declaration paths, and duplicate switch cases. Check the referenced name or declaration and remove duplicates when the message identifies one.

## E1021: Incomplete switch, invalid throw, or invalid extern

This umbrella code covers missing switch cases, unsupported thrown values, and invalid extern bindings. Add the missing cases or a catch-all pattern, throw a supported non-Void value, or check the extern declaration and its native binding.

## E1022: Invalid native layout or catch clause

This umbrella code covers native storage, layout assertions, ABI and foreign calls, and invalid catch clauses. Check the representation and signature requirements or use a supported catch type and place a Dynamic catch last.

```haxe
@:assertLayout(4)
class Counter {
	public var count:Int;
}

class Main {
	static function main():Void {}
}
```

## E1023: Value may be uninitialized

A local may be read before assignment or an abstract constructor can finish without assigning its underlying value. Initialize the value on every path before the read or exit.

## E1024: Invalid annotation, schema, or field write

This umbrella code covers annotation declarations and arguments, metadata, wire and RPC schemas, and writes to final anonymous fields. Fix the annotation or schema named in the message, or initialize the final field when creating the value.

```haxe
@:annotation
class Main {
	static function main():Void {}
}
```

## E1025: Invalid or missing conformance

This umbrella code covers invalid or missing capabilities such as Equatable, Hashable and Flags, and invalid raw-value enums, including failed synthesis and recursive requirements. Check the required conformance, member signatures, and the types of fields or enum payloads.

```haxe
enum Direction implements Equatable {
	North;

	public function equals(other:Direction):Bool return true;
}

class Main {
	static function main():Void {}
}
```

## E1026: Read-only binding or field

A write targets a final local or field or a function binding. Initialize a final value once or use a mutable binding when you need to replace it.

## E1027: Writable value storage required

A mutation or key-path operation needs a writable storage location or a compatible writable path. Apply it to mutable storage or use the path type required by the operation.

## E1028: Generic specialization is too complex

A generic specialization expanded beyond the compiler's type complexity limit. Look for recursion that nests or grows a type argument at each step and keep the recursive specialization's type arguments stable.

## E1029: Ambiguous imported name

More than one import supplies the name used at this location. Qualify the reference, alias an import, or remove the competing import.

## E1030: Inaccessible member

The code cannot access the constructor or member under its visibility rules. Use an accessible API or change visibility if the member is intended to be public.

## E1031: Internal declaration used or exposed outside its package

An `internal` type or member belongs to the package that declares it: only that package's code can name it, construct it or
reach its members, and a public declaration may not expose an internal type in what other packages see of it (a public
method's argument or result, a supertype, a typedef's type). Use the package's public API instead, make the exposing
declaration internal too, or make the internal declaration public if it is meant for other packages. A package's own tests,
built as a project of their own, can be named among its `package.friends`.
Here the `widgets` package declares `internal class LayoutCache`, and an application that depends on it uses it:

```haxe
import widgets.LayoutCache;

class Main {
	static function main():Void {
		var cache = new LayoutCache(); // widgets.LayoutCache is internal to package widgets
	}
}
```

## E1032: Public declaration without a doc comment

A package whose manifest sets `package.documentation = "required"` documents every declaration of its public API: each
public type, each of its public members, and each module-level function and variable. A member that overrides or
implements a documented one inherits that comment and needs none of its own. Write a doc comment that says what the
declaration is for, or make it `internal` if it is not for other packages. `haxeon check` and `haxeon doc` of the package
report each one:

```text
src/stats/Meter.hx:8:2: error[E1032]: Public method "Meter.reset" has no doc comment; document it, or make it internal if it is not for other packages
```

## E1033: Must-use value dropped

A value whose type implements `MustUse`, such as a `Result`, is computed and then dropped: by an expression statement, or
by a lambda whose expression body computes it where the lambda returns `Void` (`items.forEach(item -> save(item))`).
Dropping a `Result` drops its failure unseen. Handle the value (`switch`, `unwrapOr`, `try`), or drop it on purpose with
`_ = value;`.

```haxe
enum SaveError {
	Full;
}

class Main {
	static function save(text:String):Result<Int, SaveError>
		return text.byteLength() > 8 ? Err(Full) : Ok(text.byteLength());

	static function main():Void {
		save("notes"); // the Result of save is dropped
	}
}
```

## E1034: Closure parameter escapes

In the standard library and packages with `closureParameters = "borrowed"`, a required, non-nullable
function parameter is borrowed for the call unless marked `@:escaping`. The function may call it,
compare it with null, pass it to another parameter that does not keep it, or capture it in a lambda that is itself so
passed and only does those things. This one is kept: stored, returned, thrown, bound to a local, converted, passed where it
may be kept, or captured by a lambda that may outlive the call. Mark the parameter `@:escaping` (the error's fix), or stop
keeping it. One error names every such parameter of the function. A nullable or optional function parameter is always
escaping and is never reported. A package whose `closureParameters` is `"escaping"` (a project's default) reports it only where
its method overrides or implements a checked package's method, whose callers may pass a closure that does not outlive the call:
the error then names that method, and marking the parameter does not help.

## E1035: Array grown without a value

`values.resize(length)` lengthens an array with its element type's natural default: 0 for a number, false for a `Bool`,
null for a nullable type or `Dynamic`. Any other element type has none, so the new elements would be values no code
wrote: a null `String`, an object that is not there, a struct its constructor never made. The call is an error
whether or not it would grow the array at run time, and in a generic body for an element of type `T`; so is
`new Array<T>(length)` with a length other than the literal 0, which makes that many elements. Use
`truncate(length)` when the call only shortens, `resize(length, fill)` to grow with copies of `fill`, or an
`Array<Null<T>>` for slots filled later.

```haxe
class Main {
	static function main():Void {
		var names:Array<String> = [];
		names.resize(4); // four names no code wrote: names.resize(4, "") gives four empty ones
	}
}
```

## E1036: Scoped span escapes

A `runtime.memory.Span` parameter marked `@:scoped` is borrowed only for the call: the caller may lend memory that lives no
longer than the call. The function may read the span, slice it, bind it or a slice to a local, compare it, pass it to
another `@:scoped` parameter, or capture it in a lambda that is only borrowed and does only those things. This one may
keep it: returned, thrown, stored in a field, static, array, map or object, assigned to a variable of an enclosing
function, converted to `Dynamic` or an interface, used as the receiver of a method, passed to a parameter that is not
`@:scoped`, or captured by a lambda that may outlive the call. A lambda written for a callback type such as
`(@:scoped span:Span<T>) -> R`, as `NativeSpan.borrow` takes, borrows its span the same way. Copy what must outlive the
call (`span.toArray()`), or mark the callee's parameter `@:scoped`. One error names every such parameter of the function.
The same code reports `@:scoped` on a parameter that is not a span. `std.collections.Span` needs no such mark: it is a borrowed view
([E1037](#e1037-borrowed-view-escapes)) wherever it goes.

## E1037: Borrowed view escapes

A type declared `@:borrowedView`, such as `std.bytes.BytesView`, `std.memory.ArenaSlice<T>` or `std.collections.Span<T>`, reads memory
another value owns, so its values live in locals, arguments and results only. This use could keep one longer: a field (but one of another `@:borrowedView` struct), a global, an
enum case, an array, map or structure, a type argument (`Result<View, E>`, `identity<View>`), a conversion to `Dynamic` or an
interface, a `throw`, or a capture by a closure that is not only borrowed. A view made from a `scoped` binding cannot be
returned, or assigned to a variable declared outside the binding's block, either. Copy what must be kept
(`view.toBytes()`, `span.toArray()`), or keep the owner and make the view again where it is read.

The same code reports a view that is read after its memory may have ended:

- **"is used after "arena.reset()""**: the owner's `dispose()`, `reset()` or `trim()` was called on some way to this read, in an earlier
  round of a loop perhaps. Any write to a `BytesBuffer` (`"buffer.writeByte()"`) ends its views too, as it may move the bytes. Make the view after the call, or read what is needed before it.
- **"is returned past the `defer` that calls ..."**: the `defer` runs before the caller has the view. Return a copy, or let the caller
  own the arena or file.
- **"is used after an `await`"**: an `async` function's locals are kept on the heap while it waits, where a view may not be. Finish
  with the view before the `await`, or make it again after. An operand counts: in `view.get(await next())` the view waits.

## E1038: Allocation in a `@:noGc` function

A function declared `@:noGc`, itself or by its type, may not allocate on the collector's heap. The message names what could:

- **"creates ..."**, **"makes a closure"**, **"concatenates strings"**: move it to the caller and pass the
  result in.
- **"converts ... which boxes it"**: keep the value's own type.
- **"holds Null<Int> in ..."**, **"passes or takes Null<Int> from ..., a native function"**: a `Null` of a number or a struct is unboxed in locals,
  arguments, results and a class's fields, but not in a static field, an array's element, an enum's payload or a native function's
  arguments. Keep it in the first, or use a sentinel in the second.
- **"may change its receiver, on a nullable struct"**: copy it to a local of the struct's own type, and call the method on that. **"takes or
  returns Null<Vec> on an array's element"**: copy the element to a local first.
- **"keeps a Vec in a box the optimizer could not remove"**, **"keeps a List in an object the optimizer could not remove"**: found in the
  optimized code, alike in development and release builds, though HashLink and Wasm may differ. `haxeon check` and the editor
  report it as the build does. Structs and small enum values, `Ok(x)` included,
  normally need no box; a recursive enum, or a struct assigned whole while a `defer` reads it, does. Assign the struct's fields, or pass its parts.
- **"calls "f", whose result is boxed at this call"**: the call takes a struct whole, as one through a function value does. Call `f` directly.
- **"calls "f", which is not @:noGc"**: mark `f` too, if it holds to the rules.
- **"throws"**, **"has a `try`"**: throw from a function declared `@:noReturn @:noGc`, and catch in the caller.
- **"assigns a whole Vec to a local in a loop"**, **"on an array's element"**: the struct would be boxed. Assign its fields, or use a new local.
- **"overrides or implements @:noGc ..."**: a method that overrides or implements a `@:noGc` one must be declared `@:noGc` too.

## E1039: Unsafe region required

Raw memory operations (`RawPtr.load`, `RawPtr.store`, `RawPtr.offset`, `RawPtr.byteOffset`, `RawPtr.castTo`, `RawPtr.ref`, `RawPtr.frameBytes`), unchecked span construction or conversion (`Span.new`, `NativeSpan.new`, `NativeSpan.asSpan`, `NativeSpan.data`), unchecked raw block operations (`CollectedBlocks.copy`, `fill`, `free`), and calls to `unsafe` functions are only allowed inside an `unsafe { ... }` block or an `unsafe` function.

Wrap the operation in an `unsafe { ... }` block when its invariants are upheld locally, or mark the enclosing function `unsafe` when callers must uphold them. Closures declared inside an `unsafe` region do not inherit `unsafe` and must use their own `unsafe { ... }` block if needed. An `unsafe` function cannot be used directly as a function value; wrap the call in a closure with an `unsafe { ... }` block instead.

## E2001: Missing module or type

A module dependency or a type within a module could not be resolved. Check its spelling, package path, module contents, and project source roots or dependencies.

## E3001: Invalid HXI declaration

This umbrella code covers lexical, syntax, and validation errors in HXI foreign interface declarations. Check the indicated declaration and make its types, layouts, and symbols agree with the native interface.

## E4001: Shader compilation failed

The shader tool rejected a source file. Follow its message at the reported location and check included files or target-specific shader rules if relevant.

## E9001: Internal map analysis error

The compiler found a use of a map that its earlier analysis missed. Report the error with a small program that reproduces it.

## W1001: Implicit default for null

Converting a nullable value to its plain type silently substitutes a default when the value is null. Handle the null case or write the intended default explicitly with `??`.

## W1002: Static initialization cycle

Static initialization reaches a class that is already being initialized. Break the cycle or move the dependent work to a later step.

## W1004: Change to a struct value is lost

A struct is a value: binding, passing and storing one copy it. So a write into a struct local that nothing reads afterwards
does nothing: `var s = node.style; s.width = 10;` leaves `node.style` as it was, as does changing `s` after handing it
to a node (`node.style = s; s.width = 2;`), or writing a parameter, which is the caller's copy. The warning names each
write no later read of the local can see, along every path through the function. Change the value where it is kept
(`node.style.width = 10;`), or assign the local back to it.

## W1005: Unused local

A local is declared but never read: a variable, a loop, catch or pattern variable, or a named local function. A local that is
only written (`x = 1`, `x++`, `x += 1`) is reported as assigned but never read. Remove it, or rename it `_` or `_name` to keep
it on purpose. Parameters, `scoped` locals and a local read only in an inactive `#if` branch are not reported.

## W1006: Unused private declaration

A private declaration is never named in its module: a private module-level variable, a private type, or a private member
of an abstract, an enum or a private class. Only its module can use it, so nothing does. Remove it. A name written anywhere
else in the module, even in a comment or a string, keeps it from being reported; constructors, property accessors,
overrides and members with metadata are never reported.

## W1007: Unreachable statement after a try

Every branch of a `try` before the statement returns or throws, so it never runs. Haxe accepts this, so Haxeon builds it
and warns once, at the first such statement. Remove the dead code, or move it into the `try` or a `catch`. Code after any
other statement that always leaves is `E1012`.

## W1008: Local hides a built-in type

A local, a parameter or a local function is named as a built-in type with statics (`Int64`, `UInt8` and the other sized
integer types), so where it is in scope `Int64.MAX` names the local, not the type's constant. Rename the local. (`Int`,
`Float` and `String` cannot be local names at all.)

## W1009: Dynamic to a type that is not nullable

Code checked by `Strict` null safety converts a `Dynamic` (a `Reflect.field` result, a JSON value, a field read through
`Dynamic`) to a type that does not take null and has no natural default (`String`, a class, an array), without a cast. The
conversion rejects a null at run time with a `RuntimeError`, so a missing value throws where it converts rather
than where it is used. Read it as `Null<String>` and check it, or say it is meant to be present with `cast` (which keeps the
check). A type with a natural default (`Int`, `Bool`, `Null<T>`, `Dynamic`) and code that is not `Strict` do not warn.
Converting a `Dynamic` to a bare type parameter (`T`) in `Strict` code is the null-safety error `E1005` instead: the body
shared by the types `T` stands for cannot tell `String` from `Null<String>`, so no check can reject the null there.

## W1010: Throwing a value that is not an Exception

Code checked by `Strict` null safety throws a value that is not statically an `Exception` (a `String`, an `Int`, an
anonymous record, `Dynamic`). A catch of `Exception` wraps such a value in a `ValueException`, so it loses its own stack and
the catch sees a wrapper. Throw an `Exception` subclass instead, or return a `Result` for a failure the caller is expected
to handle. Code that is not `Strict` keeps to Haxe, where throwing any value is usual, and does not warn; `haxeon lint
--only throw-non-exception` lists every such throw whatever the mode. An editor with that rule on shows the rule's
finding in place of this warning, unless the warning settings make `W1010` an error.

## W1011: Catching Dynamic

Code checked by `Strict` null safety catches `Dynamic` (`catch (e:Dynamic)`, or `catch (_:Dynamic)`). Catch `Exception`
instead: it catches every thrown value too, wrapping one that is no exception in a `ValueException` whose `value` is the
thrown value, and its binding has a type. A bare `catch (e)` catches `Exception`, as in Haxe 4.2. Code that is not `Strict`
does not warn.

## W1012: Nullable number boxed in a live build

A `@:noGc` function passes or takes a `Null<Int>`, `Null<Int64>`, `Null<Float>` or another nullable number at a call through an
interface or of an overridden method, and the build is live, as `haxeon run --watch` makes it. There such a call holds the number in a
box, so that a reload may replace the method. A build that is not live keeps it in registers and does not warn, so the island still
allocates nothing in what you ship. Do not measure allocations or latency under `--watch` where this is reported.

To have none in a live build either, return a sentinel or a struct, or take a final class instead of the interface. To accept it, write
`@:noWarning("live-no-gc-box")` on the function or set `live-no-gc-box = "off"` in the manifest's `[warnings]`.

## W4001: Shader compilation warning

The shader tool reported a warning for this source location. Read its message and adjust the shader if needed.
