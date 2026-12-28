# Futures and promises

A `std.async.Future<T>` represents one eventual outcome. Consumers register
`onComplete` callbacks and the producer owns the corresponding `Promise<T>`.

| Outcome | Meaning |
| --- | --- |
| `Success(value)` | The producer completed with a value. |
| `Cancelled` | The producer settled the operation as cancelled. |
| `Stopped` | Observation ended. The work may continue. |

An operation whose failures are expected settles a `Future<Result<T, E>>`: its
error is a value, as in synchronous code. A bug in the producer throws where it
happens, in the poll or tick that runs it, rather than settling the future.

Where such a bug may not end the event loop, `Supervisor.run(work, failed)` takes what the work throws: at once, or in any
callback that it registered on a future, as each `await` does. `failed` gets the exception, and the future that `run`
answers settles as `Cancelled`. `HttpServer.onRequestAsync` runs each request so ([NET.md](NET.md#an-http-server-with-await)).
A `catch` around an `await` does not see what the awaited function throws after it waited.

The first terminal outcome wins. An observer added after completion runs
immediately. A producer can install a cancellation hook and an optional
detach hook with `Promise.setControls`. When `canCancel()` is true, `cancel()`
requests cancellation once and sets `isCancellationRequested()`. The
producer still owns settlement. `stopObserving()` settles the future as
`Stopped` and runs the detach hook to release tracking.

Futures have no scheduler of their own. Use a future on its owning
thread. Producers deliver asynchronous work from the owner's poll or tick,
such as `EventPump.poll`, `RpcConnection.poll`, or a UI frame. Work completed
elsewhere must post to the owner before settling the promise. For example,
NativeKit delivers completion events through `EventPump.poll`, where the
platform's `Requests` registry settles promises. Callbacks run on the owner
as part of settlement or immediate registration.

## Running to the end

`main` is not asynchronous. `AsyncLoop.run` calls asynchronous work and runs its thread's events until the work's future
settles, then answers its value, if it has one:

```haxe
import std.async.AsyncLoop;
import std.async.Timers;

function main():Void {
	AsyncLoop.run(async () -> {
		await Timers.delay(10);
		println("later");
	});
	final answer = AsyncLoop.run(async () -> {
		await Timers.delay(10);
		return 42;
	});
	println(answer);
}
```

An async lambda passed for a `() -> Future<T>` makes `T` what its body answers: `Void` when it is empty, ends in a call or
an `await` that gives nothing, or has a `return;`. No `return` is needed for that.

What the work throws reaches the caller, and work that ends `Cancelled` or `Stopped` throws. `AsyncLoop.runUntil(future)`
answers the `Outcome` of a future that exists already.

The events come from the thread's `EventDriver`, an interface with `pumpOnce`, `wait` and `schedule`. A library with an
event loop implements it and calls `AsyncLoop.install`; the standard library depends on none. NativeKit's `EventPump` is the
driver of the thread that started its runtime. A thread without one gets a queue for the time of the run, which is enough
for timers and workers. `AsyncLoop.current()` is the driver, and a `Scheduler` for `Future.offThread`.

- `Timers.delay` settles through the driver of the thread that called it, when that is pumped. Without a driver, it settles
  on a thread of the timer's own.
- `Future.offThread` settles through the driver when `run` is turning it, and else as its documentation says.

On Wasm the host's events come only after the program returned, so nothing there can wait for one: work that would have to
makes `run` throw. Start it and return instead; the host's timers and events go on with it.

With `haxeon-net` and `haxeon-http`, see `AsyncRuntime.run` in [NET.md](NET.md#with-await).

For repeated synchronous notifications use `std.events.EventEmitter<T>` instead. Keep the emitter private
and expose its `event` so subscribers can `connect(handler)` or `connectOnce(handler)`. Both return a
`Connection`: call `dispose()` to unsubscribe. During `emit(value)`, listeners disconnected before their turn
are skipped and new listeners wait for the next emission.
