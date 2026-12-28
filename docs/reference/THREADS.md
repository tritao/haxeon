# Threads

`std.thread` runs functions on threads of their own and shares state between them: `Thread`, `Mutex`, `Condition`,
`Semaphore`, `Once` and `ThreadLocal`. Wasm runs on one thread: importing `std.thread.Thread` there is a
compile error. On Wasm a mutex always acquires immediately, a `Once` makes its value on the first call, and a
`ThreadLocal` holds the one thread's value.
A condition wait or a semaphore acquisition that cannot proceed throws instead of blocking indefinitely;
`Condition.wait` with a nonnegative timeout and `Semaphore.tryAcquire` return false immediately in that case.

```haxe
import std.thread.Thread;

function checksums(paths:Array<String>):Array<Int> {
	var workers = [for (path in paths) Thread.spawn("app.checksum", () -> checksum(path))];
	return [for (worker in workers) worker.join()];
}
```

## Threads

`Thread.spawn(name, run)` starts a thread running `run`. Every thread has a name, which debuggers, crash dumps and
profiler captures show ([Profiling](PROFILING.md)): say what it does, and put what tells threads apart first, since
Linux keeps a name's first 15 bytes. A thread a native library started names itself with `Thread.nameCurrent(name)`.

`Thread.spawn(name, run, urgency)` also says how soon the system should run the thread's work (`ThreadUrgency`): `Interactive`
when someone is waiting on it now, as a build they started or an editor request, which a CPU with two kinds of core runs on its
fastest ones and does not slow to save power; `Normal`, or no urgency, as any thread. It is a hint the system may not take. A
thread `spawn` did not start says it with `Thread.setCurrentUrgency(urgency)`.

| Method | Does |
| --- | --- |
| `join()` | waits for the thread to finish, and answers what `run` returned |
| `wait(timeoutSeconds)` | waits up to the timeout (negative: without limit): whether the thread has finished |
| `isFinished()` | whether it has finished, without waiting |
| `name` | the name it was started with |
| `urgency` | the urgency it was started with, or null |

A `run` that throws is a bug, and is treated as one where it happens: the thread ends with the exception printed, as an
uncaught exception is, and `join` throws it again for the thread that needed the result. A thread nobody joins simply
ends; the program does not wait for it when its main function returns.

## Locks and conditions

A `Mutex` is held by one thread at a time; the thread holding it may take it again, and gives it back once for each
take. `tryAcquire()` takes it only if no other thread holds it. Give it back with `defer` so every path does:

```haxe
guard.acquire();
defer guard.release();
```

`Guarded<T>` pairs a value with a recursive lock. `guarded.with(fn)` returns `fn`'s result and releases the lock
even on a throw. Use `withVoid(fn)` for a callback with no result. Keep access to the value inside the callback.

`Monitor<T>` pairs a value with a `Condition` and its lock so threads can both read/mutate shared state and
`wait`/`signal`/`broadcast` inside `monitor.with((state, cond) -> ...)` or `monitor.withVoid(...)`, with the lock
always released via `defer`.

A `Condition` has a lock of its own. A thread holding it waits with `wait()` until another, holding it in turn, calls
`signal()` (one waiter) or `broadcast()` (all of them). `wait(timeoutSeconds)` gives up after the timeout, answering
whether it was woken. A wait can end without a signal, so wait in a loop on the state the lock guards:

```haxe
ready.acquire();
while (queue.length == 0)
	ready.wait();
var job = queue.shift();
ready.release();
```

## Semaphores

A `Semaphore` hands permits between threads: `release()` adds one and `acquire()` takes one, waiting until there is
one. A release before the acquire counts as much as one after it, so one thread can wait for another's work without a
race on who comes first. `tryAcquire(timeoutSeconds)` takes a permit only if one comes within the timeout (by default,
only one already there). `new Semaphore(permits)` starts with permits in hand, to bound how many threads do something
at once. Timeouts are measured on the monotonic clock, so a change to the system's time moves none of them.

## Values made once

A `Once<T>` holds a value that is made when it is first needed, by the first thread that asks for it, and never replaced:

```haxe
import std.collections.ReadonlyArray;
import std.thread.Once;

class Words {
	static final ALL = Once<ReadonlyArray<String>>();

	public static function all():ReadonlyArray<String>
		return ALL.get(() -> loadWords());
}
```

| Method | Does |
| --- | --- |
| `get(make)` | answers the value, running `make` to make it if there is none yet |
| `getOrTry(make)` | the same for a `make` that answers a `Result`: an `Err` is answered, and leaves no value |
| `getOrNull()` | answers the value, or null if there is none yet, without waiting |
| `isInitialized()` | whether the value has been made, which tells a made null from no value |

Threads that ask while another runs its `make` wait for it, and then share its value; once the value is made, asking takes
no lock. A `make` that throws leaves no value, so the next call runs its own. A `make` that asks the same `Once` for its
value, which it has yet to make, throws. Two values whose `make` functions ask for each other can deadlock when
two threads start from different ends: make one of them without the other.

`Once` guards the making, not the value. Give it a type that does not change, such as a `ReadonlyArray`, a struct or a class
with only `final` fields, and a value that changes to a `Guarded`. The lint rule `shared-mutable-static` accepts a
`static final` `Once<T>` when `T` is immutable, and reports it for what `T` holds otherwise ([Linting](../learn/linting.md)).

## Thread-local values

A `ThreadLocal<T>` holds a value for each thread: `value` is the calling thread's, null until that thread sets one.

## Haxe's `sys.thread`

`sys.thread` is Haxe's API, kept for code ported from Haxe as adapters over `std.thread`: `Thread.create` starts a
thread named `sys.thread`, `Lock` is a `Semaphore`, `Tls` a `ThreadLocal`, and `Mutex` and `Condition` are the ones
here. On Wasm it keeps Haxe's single-threaded behaviour instead ([Wasm backend](WASM_BACKEND.md)): a created thread runs
to completion before `create` returns.

## Channels

A `Channel<T>` passes values between threads in the order they are sent, so threads share messages instead of state.

```haxe
import std.thread.Channel;
import std.thread.Thread;

function main():Int {
	var results = new Channel<Int>();
	var worker = Thread.spawn("worker", () -> {
		for (value in 0...3)
			results.send(value * value).unwrap();
		results.close();
		return 0;
	});
	var total = 0;
	while (true)
		switch results.receive() {
			case Ok(value): total += value;
			case Err(_): break;
		}
	worker.join();
	return total; // 5
}
```

`new Channel()` and `new Channel(0)` hold any number of values; a positive capacity bounds the channel, so `send` waits while it is
full. `receive(timeoutSeconds)` waits for the next value, without limit by default. `trySend` and `tryReceive` never
wait, and `close()` ends the channel: what was sent before is still received, then `receive` answers `Closed`. Each
answers a `Result`, whose `ChannelError` is `Closed`, `Full`, `Empty` or `TimedOut`. `length()` is how many values wait.

