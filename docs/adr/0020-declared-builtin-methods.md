# 20. The built-in types' methods are declared

Date: 2026-12-03

## Status

Accepted, and implemented for `Array`, `String` and `Map`. It completes [ADR 0007](0007-standard-library-layout.md) section 21, which declared in `std.builtin` the
methods of the built-in types that are written in Haxe, for the methods the compiler implements.

## Context

`Array`, `String` and `Map` are built into the compiler. Their methods come from three places, none of them a signature:

- The methods the compiler implements (`push`, `pop`, `indexOf`, `splice`, `sort`, `charAt`, `substr`, `split`, `get`,
  `set`, `keys`...) are typed by hand, one case per name, in `CallResolver` (`typeArrayMethodInner`, `typeStringMethod`,
  `typeMapMethod`). Each case checks the count of its arguments, types each against what it expects and builds the
  typed node.
- The methods written in Haxe are functions in `std.builtin` (ADR 0007, section 21), typed as calls of those functions
  with the receiver as the first argument.
- Completion lists the built-in members as text written in `LanguageService` (`"push(value):Int"`).

So only a call can use a method the compiler implements. `run(messages.push)`, which Haxe accepts, fails with
`Field "push" requires an object`, because no type exists for the method as a value. Completion and hover can drift from
what the typer accepts, and each new method is typed by hand again.

## Decision

### 1. Every built-in method has one declaration

The methods the compiler implements are declared in `std.builtin` beside those written in Haxe, as
`static extern function`s that take the receiver first: `extern function push<T>(values:Array<T>, value:T):Int;`.
`extern` says the compiler implements the function, as for `std.Comparison.compare`. The declaration is the method's
signature, documentation and parameter names. It is the only place they are written.

Which methods the compiler implements is its registry of builders, one per method (`BuiltinMethodCalls.ARRAY_INTRINSICS`, `STRING_INTRINSICS`):
the keys are the methods, the value builds the operation and states its effects on what typing knows (an operation that
moves elements forgets the entries typing knew). The two sides are checked against each other: the typer rejects a
built-in method declared `extern` that no builder implements, and a compiler test rejects a builder whose method the
module does not declare `extern`.

### 2. A call is typed by the declaration

`values.push(x)` resolves the declaration and types its arguments as a call of it: the receiver binds the type
parameters it fixes, and each argument is typed against its parameter. That covers counts, optional parameters, named
arguments, lambdas typed from their parameter and an element still to be fixed (`var list = []; list.push(1)`). Only then
does the compiler build what the method is: `TArrayPush` and the other operations, from typed arguments. What stays per
method is what the operation is, never how its arguments are typed. The receiver's type arguments are the call's, as a
generic class's are its methods': the arguments convert to them (`floats.push(4)`). No specialization is named, so the
type arguments are not required to be known at the call (`GenericInstantiation.instantiateExpanded`). An optional
parameter is nullable, as any function's is (`text.indexOf("o", start)` with `start:Null<Int>`): where the operation has
a form without it, an argument null only at run time chooses that form then, the receiver and the arguments evaluated
once, in order (`BuiltinMethodCalls.withOptional`).

### 3. A method read as a value is the declaration bound to its receiver

`values.push`, not called, is a function of the declaration's remaining parameters. It evaluates the receiver once and
calls the method, as a static extension read as a value does (`FunctionValueCalls.boundStaticExtension`). It needs no
expected type: `var add = values.push;` has the type `Int->Int`.

### 4. Tools read the declarations

Completion and hover list a built-in type's members from its declarations, with their documentation. The member text in
`LanguageService` goes. A tool reads a module no build has loaded through a private loader, so the build is unchanged.

### 5. A compiler has its standard library

The built-in types' methods are declared in the standard library, so no program compiles without it: `Compiler` and
`LanguageService` take its root as a required argument (the SDK's, or the checkout's for its tools and tests).

### 6. Steps

One step per type, each moving all of that type's methods so no type keeps two ways of typing them: `Array`, then
`String`, then `Map`. A step adds the declarations, types calls and values through them, deletes the per-name argument
typing, and moves the type's completion to the declarations.

## Consequences

- A method the compiler implements is used as any other: as a value, with named arguments, in completion and hover.
- A new native method is a declaration plus the operation it builds.
- Error messages for a wrong call of a built-in method become those of any call (`Function "push" expects...`).
- Typing a built-in call goes through generic instantiation instead of a direct case. The steps are measured
  against the perf baselines, and any raise is recorded with this reason.
