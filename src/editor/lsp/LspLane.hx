package editor.lsp;

import std.thread.Thread.ThreadUrgency;
import sys.thread.Lock;
import sys.thread.Mutex;
import sys.thread.Thread;

/**
 * A thread that handles messages one at a time, in the order they were submitted, apart from the compiler's worker. What the
 * handler keeps is that thread's own, so it needs no lock.
 */
class LspLane<T> {
	final handle:(T) -> Void;

	/** When `idle` is to run if no message comes first (`Sys.time`), null for never. */
	final due:() -> Null<Float>;

	final idle:() -> Void;
	final queue:Array<T> = [];
	final mutex = new Mutex();

	/** Released once for each message, and once when the lane closes. */
	final arrived = new Lock();

	final stopped = new Lock();
	var closed = false;

	public function new(name:String, @:escaping handle:(T) -> Void, @:escaping due:() -> Null<Float>,
			@:escaping idle:() -> Void) {
		this.handle = handle;
		this.due = due;
		this.idle = idle;
		Thread.create(() -> {
			std.thread.Thread.nameCurrent(name);
			std.thread.Thread.setCurrentUrgency(ThreadUrgency.Interactive);
			run();
		});
	}

	/** Queues `message`. False once the lane is closed, which never handles it. */
	public function submit(message:T):Bool {
		mutex.acquire();
		var accepted = !closed;
		if (accepted)
			queue.push(message);
		mutex.release();
		if (accepted)
			arrived.release();
		return accepted;
	}

	/** Has every message submitted before handled, and ends the thread. Called once. */
	public function finish():Void {
		mutex.acquire();
		closed = true;
		mutex.release();
		arrived.release();
		stopped.wait();
	}

	function run():Void {
		try {
			while (true) {
				// A handler that overflowed the stack answered with an error; the next one must find the guard page back.
				std.thread.Thread.recoverStackOverflow();
				var deadline = due(), woken = true;
				if (deadline == null)
					arrived.wait();
				else
					woken = arrived.wait(Math.max(0, deadline - Sys.time()));
				if (!woken) {
					idle();
					continue;
				}
				mutex.acquire();
				var empty = queue.length == 0, next = empty ? null : queue.shift();
				mutex.release();
				// Each message has its release before the one of `finish`.
				if (empty)
					break;
				if (next != null)
					handle(next);
			}
		} catch (_:haxe.Exception) {
			// The client is gone: a handler answers its own failures, and only sending throws.
			mutex.acquire();
			closed = true;
			queue.truncate(0);
			mutex.release();
		}
		stopped.release();
	}
}
