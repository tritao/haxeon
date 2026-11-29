# Time

`std.time` reads the clocks: the monotonic clock, for elapsed time and deadlines, and the wall clock, for timestamps.
It also reads CPU time and sleeps. A span of time is a `Float` count of seconds, as every timeout in `std` is.

```haxe
import std.time.Clock;
import std.time.Instant;

function main():Int {
	var start = Instant.now();
	Clock.sleep(0.01);
	return start.elapsed() >= 0 ? 0 : 1;
}
```

## Elapsed time and deadlines

An `Instant` is a point on the monotonic clock, which never goes back: a change to the system's time moves none. Its
seconds count from an unspecified start, so an instant means nothing to another process.

| Call | What it answers |
| --- | --- |
| `Instant.now()` | the instant it is now |
| `instant.elapsed()` | the seconds since `instant` |
| `instant.secondsSince(earlier)` | the seconds from `earlier` to `instant`, negative when `earlier` is later |
| `instant.after(seconds)` | the instant `seconds` later: a deadline, from `Instant.now()` |
| `instant.isBefore(other)` | whether `instant` comes first |

```haxe
var deadline = Instant.now().after(5);
while (Instant.now().isBefore(deadline) && !done())
	step();
```

## The wall clock, CPU time and sleeping

`Clock` holds functions, called as `Clock.unixTime()` after `import std.time.Clock;`.

| Call | What it does |
| --- | --- |
| `Clock.unixTime()` | the seconds since the Unix epoch by the system's clock, which the system can set back or forward |
| `Clock.processCpuTime()` | the CPU time the process has used, user and system, in seconds |
| `Clock.threadCpuTime()` | the CPU time the calling thread has used, in seconds |
| `Clock.sleep(seconds)` | suspends the calling thread; 0 or less returns at once |

Measure with `Instant`, not with two readings of `unixTime()`: the wall clock can jump between them.

## On Wasm

The clocks are the host's: `performance.now()` for the monotonic clock and `Date.now()` for the wall clock. The host has
no CPU clock, so the CPU times are the time elapsed, and `sleep` returns at once, as a module must not block the thread
of the page or runtime that hosts it.

Haxe's `Sys.time` and `haxe.Timer.stamp` read the wall clock, as in Haxe, so they can jump while something is measured
with them; `Instant` cannot. `Sys.cpuTime` and `Sys.sleep` are `Clock.processCpuTime` and `Clock.sleep`.
