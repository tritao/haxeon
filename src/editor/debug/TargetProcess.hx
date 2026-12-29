package editor.debug;

import std.time.Clock;
import editor.debug.AdapterLoop.LoopTimer;
import std.bytes.Bytes;
import std.process.Child;
import std.process.ChildOutput;
import std.process.Command;
import std.process.ExitStatus;
import std.thread.Thread;

/** What a `TargetProcess` tells its owner, on the adapter's loop. */
typedef TargetEvents = {
	/** Text the program wrote to its standard output, or its standard error. */
	final output:(text:String, error:Bool) -> Void;

	/** The program has ended, and all it wrote was reported. */
	final closed:(status:ExitStatus) -> Void;
}

/** A program the adapter runs: the project's build, or the program being debugged. */
class TargetProcess {
	/** How often it is asked whether the program has ended. */
	static inline final POLL_SECONDS = 0.02;

	/** How long a program that has ended may leave its output open, held by a process it started. */
	static inline final DRAIN_SECONDS = 1.0;

	final child:Child;
	final loop:AdapterLoop;
	final events:TargetEvents;
	final timer:LoopTimer;
	var open = 2;
	var status:Null<ExitStatus> = null;
	var endedAt = 0.0;

	/**
	 * Whether a debugger traces the program. On Linux a wait for a traced child takes the stops its debugger waits for, so it is
	 * not asked whether it has ended until the debugger, which hears of it first, lets it go.
	 */
	public var traced = false;

	public var pid(get, never):Int;

	/** Whether the program is known to have ended. */
	public var exited(get, never):Bool;

	/** Starts `program`; throws a message when it cannot be. */
	public static function start(loop:AdapterLoop, program:String, arguments:Array<String>, directory:String,
			environment:Null<Map<String, String>>, events:TargetEvents):TargetProcess {
		var command =
			new Command(program).args(arguments).directory(std.fs.Path.of(directory)).stdin(Discard).stdout(Pipe)
			.stderr(Pipe);
		if (environment != null)
			for (name => value in environment)
				command.env(name, value);
		return switch command.spawn() {
			case Ok(child): new TargetProcess(loop, child, events);
			case Err(error): throw new Exception('Could not start $program: ${error.describe()}');
		}
	}

	function new(loop:AdapterLoop, child:Child, events:TargetEvents) {
		this.loop = loop;
		this.child = child;
		this.events = events;
		timer = new LoopTimer(Clock.unixTime(), POLL_SECONDS, () -> poll());
		loop.schedule(timer);
		read(child.stdout, false);
		read(child.stderr, true);
	}

	function get_pid():Int
		return child.pid;

	function get_exited():Bool {
		if (status == null && !traced) {
			status = child.exitStatus();
			if (status != null)
				endedAt = Clock.unixTime();
		}
		return status != null;
	}

	/** Asks the program to end. */
	public function terminate():Void
		if (status == null)
			child.terminate();

	/**
	 * Ends the program if it still runs, and reports nothing more of it. Its pipes stay open, as threads may be reading them:
	 * the adapter exits next.
	 */
	public function abandon():Void {
		timer.cancel();
		if (status == null)
			child.kill();
	}

	function read(stream:Null<ChildOutput>, error:Bool):Void {
		if (stream == null)
			throw new Exception("The program's output is not piped");
		var source = stream;
		Thread.spawn(error ? "adapter.stderr" : "adapter.stdout", () -> {
			var chunk = Bytes.alloc(16384), held = 0;
			while (true) {
				var count = switch source.readWithin(-1, chunk, held) {
					case Ok(count): count;
					case Err(_): 0;
				}
				var length = held + count, whole = count == 0 ? length : completeText(chunk, length);
				if (whole > 0) {
					var text = chunk.getString(0, whole);
					loop.post(() -> if (!timer.cancelled) events.output(text, error));
				}
				if (count == 0)
					break;
				held = length - whole;
				chunk.blit(0, chunk, whole, held);
			}
			loop.post(() -> open--);
		});
	}

	/** How much of the first `length` bytes ends with a whole UTF-8 character: a read can end inside one. */
	static function completeText(bytes:Bytes, length:Int):Int {
		var start = length - 1;
		while (start > 0 && length - start < 4 && (bytes.get(start) & 0xC0) == 0x80)
			start--;
		var lead = bytes.get(start), size = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1;
		return start + size > length ? start : length;
	}

	function poll():Void {
		if (!exited || (open > 0 && Clock.unixTime() - endedAt < DRAIN_SECONDS))
			return;
		timer.cancel();
		var ended = status;
		if (ended != null)
			events.closed(ended);
	}
}
