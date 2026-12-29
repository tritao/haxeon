package platform;

import compiler.core.InternalError;
import compiler.core.Paths;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.fs.Files;
import std.io.Reader;
import std.io.Stdio;
import std.io.Writer;
import std.process.Child;
import std.process.Environment;
import std.thread.Mutex;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;

/** The only build-layer boundary that starts external processes. */
class ProcessRunner {
	static final emptyBytes = Bytes.alloc(0);

	static final launchMutex = new Mutex();

	/**
	 * A copy of an environment variable, read while no launch is changing the environment. On HashLink for Windows,
	 * Environment.variable returns a String over the C runtime's own copy of the value, which the next write of that variable
	 * frees, and a launch sets its process's variables in this process while it starts it. Code that can run while
	 * actions execute reads the environment through here.
	 */
	public static function environmentValue(name:String):Null<String> {
		launchMutex.acquire();
		var value:Null<String> = null;
		try {
			value = copyOf(Environment.variable(name));
		} catch (error:Exception) {
			launchMutex.release();
			throw error;
		}
		launchMutex.release();
		return value;
	}

	/**
	 * Applies process-wide environment updates under the launch lock so concurrent child launches and
	 * `environmentValue` reads never race with them.
	 */
	public static function applyEnvironment(updates:Map<String, String>):Void {
		if (updates == null)
			return;
		launchMutex.acquire();
		try {
			for (key in updates.keys()) {
				var value = updates.get(key);
				if (value != null && Environment.variable(key) != value)
					Environment.setVariable(key, value);
			}
		} catch (error:Exception) {
			launchMutex.release();
			throw error;
		}
		launchMutex.release();
	}

	/** A String with its own storage, so that it outlives the environment entry it was read from. */
	static function copyOf(value:Null<String>):Null<String>
		return value == null ? null : Bytes.ofString(value).toString();

	/**
	 * Runs a build step that otherwise has this process's standard streams (`ProcessStatus.run`). While progress goes to standard
	 * error (`BuildOutput.onStandardError`), so does what the step prints, and it gets none of the standard input, which is the
	 * launched program's.
	 */
	public static function runStep(command:String, arguments:Array<String>):Int
		return BuildOutput.onStandardError ? run(command, arguments, null, new Map())
			: ProcessStatus.run(command, arguments);

	public static function run(command:String, arguments:Array<String>, cwd:Null<String>,
			environment:Map<String, String>,
			forwardOutput:Bool = true):Int {
		var oldEnvironment = new Map<String, Null<String>>(),
			previousDirectory:Null<String> = null,
			launched:Null<Child> = null;
		launchMutex.acquire();
		try {
			// Read under the lock: another launch may have the process in its own working directory, and recording
			// that one as "previous" would leave this process in a directory that is later deleted.
			var currentDirectory = Files.workingDirectory().toString();
			previousDirectory = currentDirectory;
			if (cwd != null && cwd != "") {
				var targetPath = HostFiles.fullPath(cwd),
					previousPath = HostFiles.fullPath(currentDirectory);
				if (targetPath == null || previousPath == null
					|| Paths.normalize(targetPath) != Paths.normalize(previousPath))
					_ = Files.setWorkingDirectory(cwd);
			}
			if (environment != null)
				for (key => value in environment) {
					oldEnvironment.set(key, copyOf(Environment.variable(key)));
					Environment.setVariable(key, value);
				}
			launched = ProcessStatus.start(command, arguments);
		} catch (error:Exception) {
			restore(previousDirectory, oldEnvironment);
			launchMutex.release();
			throw new InternalError('Could not start $command: ${Std.string(error)}');
		}
		restore(previousDirectory, oldEnvironment);
		launchMutex.release();
		if (launched == null)
			throw new InternalError('Could not start $command');
		var process:Child = launched;

		// A quiet build keeps what its processes print with its other lines, which it shows only if the build fails.
		var keep = forwardOutput && BuildOutput.capturing(),
			keptOutput = new BytesBuffer(),
			keptError = new BytesBuffer();
		var readers = new Semaphore();
		Thread.spawn("haxeon.process.stdout", function() {
			copyOutput(ProcessStatus.output(process), keep ? keptOutput : null,
				!keep && forwardOutput ? BuildOutput.progress() : null);
			readers.release();
		});
		Thread.spawn("haxeon.process.stderr", function() {
			copyOutput(ProcessStatus.errors(process), keep ? keptError : null,
				!keep && forwardOutput ? Stdio.stderr() : null);
			readers.release();
		});
		var status = ProcessStatus.wait(process);
		readers.acquire();
		readers.acquire();
		process.close();
		if (keep) {
			keepText(keptOutput, false);
			keepText(keptError, true);
		}
		return status;
	}

	/**
	 * Starts `command` and captures stdout and stderr separately while draining both streams concurrently.
	 * When `arguments` is null the command line runs through the system shell (`cmd /C` on Windows).
	 * With `timeoutSeconds > 0`, a child that does not finish in time is killed and reported with `timedOut = true` and status 124.
	 */
	public static function captureBytes(command:String, arguments:Null<Array<String>>, ?cwd:String,
			?timeoutSeconds:Float):{
				status:Int,
				stdout:Bytes,
				stderr:Bytes,
				timedOut:Bool,
				error:Null<String>
			} {
		var process:Null<Child> = null,
			previousDirectory:Null<String> = null;
		launchMutex.acquire();
		try {
			var currentDirectory = Files.workingDirectory().toString();
			previousDirectory = currentDirectory;
			if (cwd != null && cwd != "") {
				var targetPath = HostFiles.fullPath(cwd),
					previousPath = HostFiles.fullPath(currentDirectory);
				if (targetPath == null || previousPath == null
					|| Paths.normalize(targetPath) != Paths.normalize(previousPath))
					_ = Files.setWorkingDirectory(cwd);
			}
			process = ProcessStatus.start(command, arguments);
		} catch (error:Exception) {
			restoreDirectory(previousDirectory);
			launchMutex.release();
			return {
				status: 127,
				stdout: emptyBytes,
				stderr: emptyBytes,
				timedOut: false,
				error: Std.string(error)
			};
		}
		restoreDirectory(previousDirectory);
		launchMutex.release();
		if (process == null)
			return {
				status: 127,
				stdout: emptyBytes,
				stderr: emptyBytes,
				timedOut: false,
				error: 'Could not start $command'
			};
		var child:Child = process;

		var stdoutBytes = emptyBytes,
			stderrBytes = emptyBytes,
			timedOut = false,
			status:Null<Int> = null;
		var readers = new Semaphore();
		if (timeoutSeconds != null && timeoutSeconds > 0) {
			var stateMutex = new Mutex(),
				finishedCount = 0,
				abandoned = false,
				closed = false,
				capturedStdout = emptyBytes,
				capturedStderr = emptyBytes,
				stdoutFinished = false,
				stderrFinished = false;
			function finishReader(isStderr:Bool, data:Bytes):Void {
				var shouldClose = false;
				stateMutex.acquire();
				if (isStderr) {
					capturedStderr = data;
					stderrFinished = true;
				} else {
					capturedStdout = data;
					stdoutFinished = true;
				}
				finishedCount++;
				if (abandoned && finishedCount == 2 && !closed) {
					closed = true;
					shouldClose = true;
				}
				stateMutex.release();
				readers.release();
				if (shouldClose)
					closeChild(child, true);
			}
			Thread.spawn("haxeon.process.capture.stderr", function() {
				finishReader(true, readStream(ProcessStatus.errors(child)));
			});
			Thread.spawn("haxeon.process.capture.stdout", function() {
				finishReader(false, readStream(ProcessStatus.output(child)));
			});
			var deadline = Clock.unixTime() + timeoutSeconds, waited = 0;
			while (waited < 2) {
				var remaining = deadline - Clock.unixTime();
				if (remaining <= 0 || !readers.tryAcquire(remaining)) {
					timedOut = true;
					try
						child.kill()
					catch (_:Exception) {}
					break;
				}
				waited++;
			}
			if (timedOut) {
				// Reap the killed direct child briefly so POSIX processes do not remain zombies while pipes drain.
				reapChild(child, 0.15);
				var drainDeadline = Clock.unixTime() + 2.0;
				while (waited < 2) {
					var remaining = drainDeadline - Clock.unixTime();
					if (remaining <= 0 || !readers.tryAcquire(remaining))
						break;
					waited++;
				}
			} else {
				status = try ProcessStatus.poll(child) catch (_:Exception) null;
				while (status == null) {
					var remaining = deadline - Clock.unixTime();
					if (remaining <= 0) {
						timedOut = true;
						try
							child.kill()
						catch (_:Exception) {}
						reapChild(child, 0.15);
						break;
					}
					Clock.sleep(remaining < 0.01 ? remaining : 0.01);
					status = try ProcessStatus.poll(child) catch (_:Exception) null;
				}
			}
			var shouldCloseNow = false;
			stateMutex.acquire();
			if (finishedCount == 2) {
				stdoutBytes = capturedStdout;
				stderrBytes = capturedStderr;
				if (!closed) {
					closed = true;
					shouldCloseNow = true;
				}
			} else {
				abandoned = true;
				stdoutBytes = stdoutFinished ? capturedStdout : emptyBytes;
				stderrBytes = stderrFinished ? capturedStderr : emptyBytes;
			}
			stateMutex.release();
			if (shouldCloseNow)
				closeChild(child, status == null);
		} else {
			Thread.spawn("haxeon.process.capture.stderr", function() {
				stderrBytes = readStream(ProcessStatus.errors(child));
				readers.release();
			});
			stdoutBytes = readStream(ProcessStatus.output(child));
			readers.acquire();
			status = ProcessStatus.wait(child);
			try
				child.close()
			catch (_:Exception) {}
		}
		return {
			status: timedOut ? 124 : (status == null ? 1 : status),
			stdout: stdoutBytes,
			stderr: stderrBytes,
			timedOut: timedOut,
			error: timedOut ? 'Timed out after ${timeoutSeconds}s running $command' : null
		};
	}

	public static function capture(command:String, arguments:Null<Array<String>>,
			?timeoutSeconds:Float):{
				status:Int,
				output:String
			} {
		var result = captureBytes(command, arguments, null, timeoutSeconds);
		if (result.error != null)
			return {status: result.status, output: result.error};
		var stdout = result.stdout.length == 0 ? "" : result.stdout.toString(),
			stderr = result.stderr.length == 0 ? "" : result.stderr.toString();
		return {status: result.status, output: stderr.isEmpty() ? stdout : stdout + stderr};
	}

	static function readStream(input:Reader):Bytes {
		return try ProcessStatus.readAll(input) catch (_:Exception) emptyBytes;
	}

	static function reapChild(child:Child, maxWaitSeconds:Float):Null<Int> {
		var code:Null<Int> = try ProcessStatus.poll(child) catch (_:Exception) null;
		if (code != null || maxWaitSeconds <= 0)
			return code;
		var deadline = Clock.unixTime() + maxWaitSeconds;
		while (code == null) {
			var remaining = deadline - Clock.unixTime();
			if (remaining <= 0)
				break;
			Clock.sleep(remaining < 0.01 ? remaining : 0.01);
			code = try ProcessStatus.poll(child) catch (_:Exception) null;
		}
		return code;
	}

	static function closeChild(child:Child, tryReap:Bool):Void {
		if (tryReap)
			try
				ProcessStatus.poll(child)
			catch (_:Exception) {}
		try
			child.close()
		catch (_:Exception) {}
	}

	static function restoreDirectory(previousDirectory:Null<String>):Void {
		if (previousDirectory == null || previousDirectory == "")
			return;
		try {
			var currentPath:Null<String> = try HostFiles.fullPath(Files.workingDirectory().toString())
				catch (_:Exception) null;
			var previousPath:Null<String> = try HostFiles.fullPath(previousDirectory) catch (_:Exception) null;
			if (currentPath == null || previousPath == null)
				_ = Files.setWorkingDirectory(previousDirectory);
			else if (Paths.normalize(currentPath) != Paths.normalize(previousPath))
				_ = Files.setWorkingDirectory(previousDirectory);
		} catch (_:Exception) {}
	}

	static function restore(previousDirectory:Null<String>, oldEnvironment:Map<String, Null<String>>):Void {
		for (key in oldEnvironment.keys()) {
			var previous = oldEnvironment.get(key);
			try {
				if (previous == null)
					Environment.removeVariable(key);
				else
					Environment.setVariable(key, previous);
			} catch (_:Exception) {}
		}
		restoreDirectory(previousDirectory);
	}

	/** Hands a kept stream to the build's output, which records it as it records its own lines. */
	static function keepText(output:BytesBuffer, error:Bool):Void {
		var text = output.getBytes().toString();
		if (text.endsWith("\n"))
			text = text.removeSuffix("\n");
		if (text == "")
			return;
		if (error)
			BuildOutput.error(text);
		else
			BuildOutput.line(text);
	}

	/**
	 * Drains `input`: into `kept` while the build keeps its output, else to `output` (recording it for the listener) when
	 * forwarding, else nowhere.
	 */
	static function copyOutput(input:Reader, kept:Null<BytesBuffer>, output:Null<Writer>):Void {
		try {
			var bytes = Bytes.alloc(8192);
			while (true) {
				var count = switch input.read(bytes, 0, bytes.length) {
					case Ok(count): count;
					case Err(_): 0;
				}
				if (count <= 0)
					break;
				if (kept != null)
					kept.addBytes(bytes, 0, count);
				else if (output != null) {
					HostFiles.written(output.write(bytes, 0, count));
					HostFiles.written(output.flush());
					OutputCapture.recordBytes(bytes, 0, count);
				}
			}
		} catch (_:Exception) {}
	}

}
