package haxeon.platform.async;

import haxeon.platform.event.EventPump;
import std.async.AsyncLoop;
import std.async.Future;

/**
 * Runs asynchronous work over an event pump, so that a program without windows writes no polling loop:
 *
 * ```haxe
 * final runtime = Runtime.startHeadless();
 * defer runtime.dispose();
 * AsyncRuntime.run(runtime.events, async () -> {
 * 	println(await Dns.resolveAsync("example.com"));
 * });
 * ```
 */
class AsyncRuntime {
	/**
	 * Calls `work` and polls `events`, waiting while nothing happens, until the future it answers settles. Throws
	 * when it was cancelled or stopped, and what the work or any handler of the pump throws. Everything else that uses
	 * the pump goes on meanwhile. On the web, whose events come only after the program returned, work that has to wait throws.
	 */
	public static function run(events:EventPump, work:() -> Future<Void>):Void
		AsyncLoop.run(work, events);

	/** `run`, for work with a value, which it answers. */
	public static function evaluate<T>(events:EventPump, work:() -> Future<T>):T
		return AsyncLoop.evaluate(work, events);
}
