package driver;

import platform.ProcessStatus;
import runtime.SystemRandom;
import std.Exception;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.io.IoError;
import std.process.Child;
import std.process.ChildOutput;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;

/** What a test main did: its exit status, and what it wrote. */
typedef MainOutcome = {
	var status:Int;
	var output:String;
}

/** What a worker wrote to one stream for one main; `ended` when the stream ended instead of answering. */
private typedef StreamAnswer = {
	var text:String;
	var ended:Bool;
}

/**
 * One of a worker's output streams, read all the time so the worker never blocks on a full pipe, and split at its answers.
 * The thread that reads it uses the worker's process, so `stop` it before closing that.
 */
private class AnswerStream {
	/** How long a read waits before it looks whether `stop` was called. */
	static inline final STOP_CHECK_SECONDS = 0.05;

	final token:Bytes;
	final answers:Array<StreamAnswer> = [];
	final lock = new Mutex();
	final answered = new Semaphore();
	var unanswered = new BytesBuffer();
	var stopping = false;
	final reader:Thread<Void>;

	public function new(input:ChildOutput, token:String) {
		this.token = Bytes.ofString(token);
		reader = Thread.spawn("test", () -> read(input));
	}

	/**
	 * Ends the thread that reads the stream, and returns once it has. The stream need not have ended: a process the worker
	 * started may still hold it open.
	 */
	public function stop():Void {
		lock.acquire();
		stopping = true;
		lock.release();
		reader.join();
	}

	function stopRequested():Bool {
		lock.acquire();
		var requested = stopping;
		lock.release();
		return requested;
	}

	function read(input:ChildOutput):Void {
		var chunk = Bytes.alloc(1 << 14), held = Bytes.alloc(0);
		while (!stopRequested()) {
			var count = switch input.readWithin(STOP_CHECK_SECONDS, chunk) {
				case Ok(got): got;
				case Err(IoError.TimedOut): continue;
				case Err(_): 0;
			}
			if (count == 0)
				break;
			var joined = Bytes.alloc(held.length + count);
			joined.blit(0, held, 0, held.length);
			joined.blit(held.length, chunk, 0, count);
			held = joined;
			var at = find(held);
			while (at >= 0) {
				write(held, at);
				answer(false);
				held = held.sub(at + token.length, held.length - at - token.length);
				at = find(held);
			}
			// All but what may be the start of a token is the main's.
			var settled = held.length - token.length + 1;
			if (settled > 0) {
				write(held, settled);
				held = held.sub(settled, held.length - settled);
			}
		}
		write(held, held.length);
		answer(true);
	}

	function find(bytes:Bytes):Int {
		for (start in 0...bytes.length - token.length + 1) {
			var matched = 0;
			while (matched < token.length && bytes.get(start + matched) == token.get(matched))
				matched++;
			if (matched == token.length)
				return start;
		}
		return -1;
	}

	function write(bytes:Bytes, length:Int):Void {
		lock.acquire();
		unanswered.addBytes(bytes, 0, length);
		lock.release();
	}

	function answer(ended:Bool):Void {
		var text = written();
		lock.acquire();
		answers.push({text: text, ended: ended});
		lock.release();
		answered.release();
	}

	/** What was written since the last answer, which it takes. */
	public function written():String {
		lock.acquire();
		var text = unanswered.getBytes().toString();
		unanswered = new BytesBuffer();
		lock.release();
		return text;
	}

	/** The next answer, or null when none comes before `deadline`. */
	public function next(deadline:Float):Null<StreamAnswer> {
		if (!answered.tryAcquire(Math.max(0, deadline - Clock.unixTime())))
			return null;
		lock.acquire();
		var answer = answers.shift();
		lock.release();
		return answer;
	}
}

/** A process that runs test mains one after another (`NamedMains`), in a run directory of its own (`RunDirectory`). */
private class MainWorker {
	final process:Child;
	final directory:Null<RunDirectory>;
	final stdout:AnswerStream;
	final stderr:AnswerStream;

	/** The mains that ran here, in order. */
	public final ran:Array<String> = [];

	/** Whether another main may run here: not once one ended the process, or left the directory changed for good. */
	public var usable(default, null) = true;

	public function new(root:String, hl:String, program:String) {
		var token = 'haxeon-main-returned-${SystemRandom.next(0x3fffffff)}-${SystemRandom.next(0x3fffffff)}',
			made = RunDirectory.create(root);
		directory = made;
		process = NamedMains.start(NamedMains.WORKER,
			() -> made == null ? ProcessStatus.start(hl, [program]) : made.start([hl, program]));
		stdout = new AnswerStream(process.stdout ?? throw new Exception("The worker's standard output is not piped"),
			token);
		stderr = new AnswerStream(process.stderr ?? throw new Exception("The worker's standard error is not piped"),
			token);
		send(token);
	}

	/** Writes a line to the worker. One that already ended does not read it; its streams have ended too, which says so. */
	function send(line:String):Void
		try {
			var input = process.stdin ?? throw new Exception("The worker's standard input is not piped");
			_ = input.writeText(line + "\n").unwrap();
			_ = input.flush().unwrap();
		} catch (_:Exception) {}

	/** Runs the main `name` and waits for it, `seconds` at most. */
	public function run(name:String, seconds:Float):MainOutcome {
		var deadline = Clock.unixTime() + seconds;
		send(name);
		var output = stdout.next(deadline), errors = stderr.next(deadline);
		if (output == null || errors == null) {
			usable = false;
			process.kill();
			var drained = Clock.unixTime() + 5, text = output?.text ?? stdout.next(drained)?.text ?? stdout.written();
			text += errors?.text ?? stderr.next(drained)?.text ?? stderr.written();
			return {status: 124, output: text + '\nTIMEOUT: $name exceeded ${Math.trunc(seconds)}s and was killed\n'};
		}
		var text = output.text + errors.text;
		if (output.ended || errors.ended) {
			usable = false;
			return {
				status: ProcessStatus.wait(process),
				output: text
			};
		}
		ran.push(name);
		usable = directory == null || directory.restore();
		return {status: 0, output: text};
	}

	/** Ends the process, which exits once its input ends, and removes its directory. */
	public function close():Void {
		// `wait` closes the input; a worker that does not exit in time is killed by closing its process.
		if (usable)
			_ = process.wait(10);
		else
			process.kill();
		stdout.stop();
		stderr.stop();
		process.close();
		directory?.remove();
	}
}

/**
 * The processes the test mains run in. Each runs one main at a time, and goes back to the pool when the main returned; one that a
 * main ended (it threw, exited, crashed or ran out of time) is replaced, so that main alone fails.
 */
class MainWorkers {
	/** How many of the mains that ran in its process before it a failure names. */
	static inline final NAMED_BEFORE = 5;

	final root:String;
	final hl:String;
	final program:String;
	final idle:Array<MainWorker> = [];
	final lock = new Mutex();

	public function new(root:String, hl:String, program:String) {
		this.root = root;
		this.hl = hl;
		this.program = program;
	}

	/** Runs the main `name` in an idle worker, or a new one. A failure says which mains ran in its process before it. */
	public function run(name:String, seconds:Float):MainOutcome {
		lock.acquire();
		var idling = idle.pop();
		lock.release();
		var worker = idling ?? new MainWorker(root, hl, program), outcome = worker.run(name, seconds);
		if (outcome.status != 0 && worker.ran.length > 0)
			outcome.output +=
				'NOTE: $name ran in a worker after ${worker.ran.length} other mains, the last ${worker.ran.slice(-NAMED_BEFORE).join(", ")}; --fresh-mains runs each main in a process of its own\n';
		if (worker.usable) {
			lock.acquire();
			idle.push(worker);
			lock.release();
		} else
			worker.close();
		return outcome;
	}

	public function close():Void {
		lock.acquire();
		for (worker in idle)
			worker.close();
		idle.truncate(0);
		lock.release();
	}
}
