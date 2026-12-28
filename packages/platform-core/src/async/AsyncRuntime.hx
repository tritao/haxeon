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
 * 	println((await Dns.resolve("example.com")).unwrap());
 * });
 * ```
 */
class AsyncRuntime {
	/**
	 * Calls `work` and polls `events`, waiting while nothing happens, until the future it answers settles, and answers
	 * its value, if it has one. Throws when it was cancelled or stopped, and what the work or any handler of the pump
	 * throws. Everything else that uses the pump goes on meanwhile. On the web, whose events come only after the program
	 * returned, work that has to wait throws.
	 */
	public static function run<T>(events:EventPump, work:() -> Future<T>):T
		return AsyncLoop.run(work, events);
}
