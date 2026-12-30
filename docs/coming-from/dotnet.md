# Coming from .NET

Classes, interfaces, generics, and inferred locals will look familiar if you write C#. Development builds run in a VM
derived from HashLink; desktop release builds compile generated C ahead of time into a native executable.
[.NET publishing](https://learn.microsoft.com/en-us/dotnet/core/deploying/) · [Shipping](../guides/05-shipping.md)

Haxeon uses its own standard library and package manager—there is no CLR assembly or NuGet compatibility, and no
`async`/`await` task scheduler. [Futures](../reference/ASYNC.md) run callbacks on the owner's thread. For native calls,
import a C or C++ header or link a Rust `cdylib`. For desktop UI, use the `ui` package.
[C and C++ interop](../guides/04-calling-c-and-cpp.md) · [Rust interop](../guides/07-calling-rust.md) · [UI basics](../guides/03-ui-basics.md)

## Deterministic cleanup (`using` → `scoped var` and `defer`)

```csharp
using var guard = new Guard();
try {
    Console.WriteLine("work");
} finally {
    Console.WriteLine("cleanup");
}
```

```haxe
function runScope():Void {
	scoped var guard = Guard();
	defer println("cleanup");
	println("work");
}
```

Both `scoped var` and `defer` unwind in reverse registration order when the enclosing block exits, including on early
returns, propagated `Err`, and exceptions.

## Value keys and nullables (`record struct` + `string?`)

```csharp
readonly record struct Cell(int Row, int Col = 0);

string FormatLabel(Dictionary<Cell, string> labels, Cell key) {
    string? found = labels.GetValueOrDefault(key);
    return found?.Trim() ?? "missing";
}
```

```haxe
struct Cell implements Hashable {
	public final row:Int;
	public final col:Int = 0;
}

function formatLabel(labels:Map<Cell, String>, key:Cell):String {
	final found:Null<String> = labels.get(key);
	return found?.trim() ?? "missing";
}
```

## Quick reference

| In .NET or C# | In Haxeon |
|---|---|
| `dotnet run` | `haxeon run` builds and runs in the VM. `haxeon run --watch` patches apps with the [live entry points](../guides/02-live-editing.md). |
| `dotnet publish` (Native AOT) | `haxeon build --build-mode=release` with a platform runner and C toolchain. |
| `.csproj` and `PackageReference` | `haxeon.toml` defines the entry point, targets, and dependencies. |
| `string?`, `int?`, and `??` | `Null<String>`, `Null<Int>`, `?.`, and `??`. Strict null safety is on by default. |
| `readonly` local / field | `final` prevents reassignment (and works on constructor parameters). |
| `foreach` | `for (item in collection)` using `hasNext()` and `next()`. |
| LINQ `.Where().Select().ToArray()` | `xs.iterator().filter(f).map(g).toArray()` (lazy) and `xs.fold(init, (acc, x) -> ...)`. |
| Exceptions for expected errors | `Result<T, E>` with postfix `?` or prefix `try` to propagate `Err`. |
| `using` with `IDisposable` | `scoped var` calls `dispose()` on a `Disposable` at block exit; `defer` handles arbitrary cleanup. |
| `record struct` | `struct` implementing `Equatable`, or `Hashable` to use it as a map key. |
| P/Invoke | Import C or C++ headers via [FFI](../guides/04-calling-c-and-cpp.md), or bind a Rust `cdylib` with [`.hxi`](../guides/07-calling-rust.md). |

[Classes, interfaces and structures](../learn/types.md) · [Cleanup](../learn/cleanup.md) · [C# nullable reference types](https://learn.microsoft.com/en-us/dotnet/csharp/fundamentals/null-safety/nullable-reference-types)
