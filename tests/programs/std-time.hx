import std.time.Clock;
import std.time.Instant;

// std.time: the monotonic clock's instants for elapsed time and deadlines, the wall clock, CPU time and sleeping.
function main():Int {
	var start = Instant.now();
	if (start.elapsed() < 0 || Instant.now().isBefore(start))
		return 1;
	// A deadline: an instant after now, which now comes before.
	var deadline = start.after(3600);
	// (t + 3600) - t is 3600 up to the rounding of t's last bit.
	if (!start.isBefore(deadline) || deadline.isBefore(start) || Math.abs(deadline.secondsSince(start) - 3600) > 1e-6)
		return 2;
	if (Math.abs(start.secondsSince(deadline) + 3600) > 1e-6 || !start.after(-1).isBefore(start))
		return 3;
	// Wasm's sleep returns at once; elsewhere it waits at least as long as asked.
	Clock.sleep(0.02);
	Clock.sleep(0);
	Clock.sleep(-1);
	#if !wasm
	if (start.elapsed() < 0.015)
		return 4;
	#end
	var later = Instant.now();
	if (later.isBefore(start) || later.secondsSince(start) < 0)
		return 5;
	// The wall clock is past 2023-11-14 (1.7e9 seconds), and CPU time never runs backwards.
	if (Clock.unixTime() < 1.7e9)
		return 6;
	var process = Clock.processCpuTime(), thread = Clock.threadCpuTime();
	if (process < 0 || thread < 0 || Clock.processCpuTime() < process || Clock.threadCpuTime() < thread)
		return 7;
	return 42;
}
