package std.time;

/*
 * The wall clock, CPU time and sleeping, called as `Clock.unixTime()` after `import std.time.Clock;`. Elapsed time and
 * deadlines are measured with `Instant`, on the monotonic clock. A span of time is `Float` seconds, as every timeout in
 * `std` is.
 */

@:hlNative("std", "sys_time")
internal extern function wallSeconds():Float;

@:hlNative("std", "sys_cpu_time")
internal extern function processCpuSeconds():Float;

@:hlNative("std", "sys_thread_cpu_time")
internal extern function threadCpuSeconds():Float;

@:hlNative("std", "sys_sleep")
internal extern function sleepSeconds(seconds:Float):Void;

/**
 * The seconds since the Unix epoch (1970-01-01T00:00:00Z) by the system's clock, with a fractional part: a timestamp. The
 * system can set its clock back or forward, so two readings do not measure the time between them; `Instant` does.
 */
function unixTime():Float
	return wallSeconds();

/** The CPU time the process has used, user and system, in seconds. On Wasm, whose host has no CPU clock, the time elapsed. */
function processCpuTime():Float
	return processCpuSeconds();

/** The CPU time the calling thread has used, in seconds. On Wasm, the time elapsed. */
function threadCpuTime():Float
	return threadCpuSeconds();

/**
 * Suspends the calling thread for `seconds`; a count of 0 or less returns at once. On Wasm it returns at once too: a module
 * runs on its host's thread, which it must not block.
 */
function sleep(seconds:Float):Void
	if (seconds > 0)
		sleepSeconds(seconds);
