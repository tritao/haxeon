# Coming from Go

Haxeon keeps small functions, key-value loops, and cleanup next to resource acquisition. The biggest trap is `defer`:
in Go, `defer` evaluates its arguments at registration and runs when the **function** returns; in Haxeon, `defer` runs
when its enclosing **block** exits and reads locals at exit time. A `defer` inside a loop runs on every iteration.
[Go spec](https://go.dev/ref/spec#Defer_statements) · [Scoped cleanup](../reference/SCOPED_CLEANUP.md)

Ordinary interfaces are nominal (`implements Named`), while protocols such as iteration match structurally. For worker
threads and channels outside Wasm, use [`std.thread`](../reference/THREADS.md). Translate `(value, err)` returns to
[`Result<T, E>`](../learn/errors.md); both postfix `?` and prefix `try` unwrap `Ok` or return `Err` early.
[Types](../learn/types.md) · [Enums and pattern matching](../learn/enums-and-patterns.md) · [Iteration](../reference/ITERATION.md)

## `defer`: block exit and late binding

```go
func showDefer() {
    x := 1
    defer fmt.Printf("x=%d\n", x) // prints x=1
    x = 2
}
```

```haxe
function showDefer():Void {
	var x = 1;
	final snap = x;
	defer println('snap=$snap x=$x');
	x = 2;
}
```

## Errors (`err != nil` → `Result<T, E>` and `?` / `try`)

```go
func doublePort(text string) (int, error) {
    port, err := strconv.Atoi(text)
    if err != nil {
        return 0, err
    }
    return port * 2, nil
}
```

```haxe
function doublePort(text:String):Result<Int, ParseError> {
	final port = Int.parse(text)?;
	return Ok(port * 2);
}
```

## Quick reference

| In Go | In Haxeon |
|---|---|
| `go run .` | `haxeon run` builds and runs in the VM. |
| `go build` (native binary) | `haxeon build --build-mode=release` compiles generated C into an executable. |
| `go.mod` | `haxeon.toml` defines source roots, entry point, and dependencies. |
| `for i, v := range items` | `for (i => v in items)`. |
| `defer f(x)` | `defer f(x);` at block exit; snapshot `x` into a `final` local if it changes. |
| `v, ok := counts[key]` | `counts.get(key)` (returns `Null<T>`) or `counts.exists(key)`. |
| `go fn()` / `chan T` / `sync.Mutex` | `Thread.spawn`, `Channel<T>`, and `Guarded<T>` (outside Wasm). |
| Implicit interfaces | `implements Interface` for classes and structs; structural for iteration. |
| `struct` as map key | `struct` implementing `Hashable`. |
| `go test` | `@:test` functions run with `haxeon test`. |
| `gofmt` | `haxeon fmt`. |

[Project manifest](../reference/MANIFEST.md) · [Value equality](../reference/STRUCTURAL_EQUALITY.md) · [C and C++ interop](../guides/04-calling-c-and-cpp.md)
