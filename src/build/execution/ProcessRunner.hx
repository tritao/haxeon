package build.execution;

import compiler.core.InternalError;
import haxe.io.Bytes;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;
#if (target.threaded && !eval)
import sys.thread.Lock;
import sys.thread.Mutex;
import sys.thread.Thread;
#end

/** The only build-layer boundary that starts external processes. */
class ProcessRunner {
	static var waveCounter = 0;
	static final emptyBytes = Bytes.alloc(0);

	#if (target.threaded && !eval)
	static final launchMutex = new Mutex();
	#end

	/**
	 * A copy of an environment variable, read while no launch is changing the environment. On HashLink for Windows,
	 * Sys.getEnv returns a String over the C runtime's own copy of the value, which the next Sys.putEnv of that variable
	 * frees, and a launch sets its process's variables in this process while it starts it. Code that can run while
	 * actions execute reads the environment through here.
	 */
	public static function environmentValue(name:String):Null<String> {
		#if (target.threaded && !eval)
		launchMutex.acquire();
		var value:Null<String> = null;
		try {
			value = copyOf(Sys.getEnv(name));
		} catch (error:haxe.Exception) {
			launchMutex.release();
			throw error;
		}
		launchMutex.release();
		return value;
		#else
		return copyOf(Sys.getEnv(name));
		#end
	}

	/**
	 * Applies process-wide environment updates under the launch lock so concurrent child launches and
	 * `environmentValue` reads never race with `Sys.putEnv`.
	 */
	public static function applyEnvironment(updates:Map<String, String>):Void {
		if (updates == null)
			return;
		#if (target.threaded && !eval)
		launchMutex.acquire();
		try {
			for (key in updates.keys()) {
				var value = updates.get(key);
				if (value != null && Sys.getEnv(key) != value)
					Sys.putEnv(key, value);
			}
		} catch (error:haxe.Exception) {
			launchMutex.release();
			throw error;
		}
		launchMutex.release();
		#else
		for (key in updates.keys()) {
			var value = updates.get(key);
			if (value != null && Sys.getEnv(key) != value)
				Sys.putEnv(key, value);
		}
		#end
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
		return build.BuildOutput.onStandardError ? run(command, arguments, null, new Map())
			: ProcessStatus.run(command, arguments);

	public static function run(command:String, arguments:Array<String>, cwd:Null<String>,
			environment:Map<String, String>,
			forwardOutput:Bool = true):Int {
		#if (target.threaded && !eval)
		var oldEnvironment = new Map<String, Null<String>>(),
			previousDirectory:Null<String> = null,
			launched:Null<Process> = null;
		launchMutex.acquire();
		try {
			// Read under the lock: another launch may have the process in its own working directory, and recording
			// that one as "previous" would leave this process in a directory that is later deleted.
			var currentDirectory = Sys.getCwd();
			previousDirectory = currentDirectory;
			if (cwd != null && cwd != "") {
				var targetPath = FileSystem.fullPath(cwd),
					previousPath = FileSystem.fullPath(currentDirectory);
				if (targetPath == null || previousPath == null
					|| Path.normalize(targetPath) != Path.normalize(previousPath))
					Sys.setCwd(cwd);
			}
			if (environment != null)
				for (key => value in environment) {
					oldEnvironment.set(key, copyOf(Sys.getEnv(key)));
					Sys.putEnv(key, value);
				}
			launched = new Process(command, arguments);
		} catch (error:haxe.Exception) {
			restore(previousDirectory, oldEnvironment);
			launchMutex.release();
			throw new InternalError('Could not start $command: ${Std.string(error)}');
		}
		restore(previousDirectory, oldEnvironment);
		launchMutex.release();
		if (launched == null)
			throw new InternalError('Could not start $command');
		var process:Process = launched;

		// A quiet build keeps what its processes print with its other lines, which it shows only if the build fails.
		var keep = forwardOutput && build.BuildOutput.capturing(),
			keptOutput = new haxe.io.BytesOutput(),
			keptError = new haxe.io.BytesOutput();
		var readers = new Lock();
		Thread.create(function() {
			portable.CurrentThread.setName("haxeon.process.stdout");
			copyOutput(process.stdout, keep ? keptOutput : forwardOutput ? build.BuildOutput.progress() : null, !keep);
			readers.release();
		});
		Thread.create(function() {
			portable.CurrentThread.setName("haxeon.process.stderr");
			copyOutput(process.stderr, keep ? keptError : forwardOutput ? Sys.stderr() : null, !keep);
			readers.release();
		});
		var status = process.exitCode();
		readers.wait();
		readers.wait();
		process.close();
		if (keep) {
			keepText(keptOutput, false);
			keepText(keptError, true);
		}
		return status == null ? 1 : status;
		#else
		var previousDirectory = Sys.getCwd(), oldEnvironment = new Map<String, Null<String>>(), status = 1;
		var failure:Null<haxe.Exception> = null;
		try {
			if (cwd != null
				&& cwd != ""
				&& Path.normalize(FileSystem.fullPath(cwd)) != Path.normalize(FileSystem.fullPath(previousDirectory)))
				Sys.setCwd(cwd);
			if (environment != null)
				for (key => value in environment) {
					oldEnvironment.set(key, copyOf(Sys.getEnv(key)));
					Sys.putEnv(key, value);
				}
			if (forwardOutput) {
				status = Sys.command(command, arguments);
			} else {
				var process = new sys.io.Process(command, arguments);
				process.stdout.readAll();
				process.stderr.readAll();
				var exitCode = process.exitCode();
				status = exitCode == null ? 1 : exitCode;
				process.close();
			}
		} catch (error:haxe.Exception) {
			failure = error;
		}
		for (key in oldEnvironment.keys()) {
			var previous = oldEnvironment.get(key);
			Sys.putEnv(key, previous == null ? "" : previous);
		}
		if (Path.normalize(FileSystem.fullPath(Sys.getCwd())) != Path.normalize(FileSystem.fullPath(previousDirectory)))
			Sys.setCwd(previousDirectory);
		if (failure != null)
			throw failure;
		return status;
		#end
	}

	/** Runs a ready process wave concurrently, including eval runtimes with blocking process waits. */
	public static function runConcurrent(tasks:Array<{
		command:String,
		arguments:Array<String>,
		cwd:String,
		environment:Map<String, String>
	}>, workerCount:Int, buildRoot:String):Array<Int> {
		if (tasks.length == 0)
			return [];
		#if (target.threaded && !eval)
		return [
			for (task in tasks)
				run(task.command, task.arguments, task.cwd, task.environment)
		];
		#else
		if (tasks.length == 1 || workerCount <= 1 || (Sys.systemName() != "Linux" && Sys.systemName() != "Mac"))
			return [
				for (task in tasks)
					run(task.command, task.arguments, task.cwd, task.environment)
			];
		var waveDirectory = createWaveDirectory(buildRoot),
			scriptPath = Path.join([waveDirectory, "run.sh"]),
			statuses:Array<Int> = [];
		var script = new StringBuf();
		script.add("#!/bin/sh\nset +e\n");
		for (index in 0...tasks.length) {
			var task = tasks[index],
				stdoutPath = Path.join([waveDirectory, 'stdout-$index']),
				stderrPath = Path.join([
					waveDirectory,
					'stderr-$index'
				]),
				command = [
					for (key in sortedKeys(task.environment))
						shellQuote('$key=${task.environment.get(key)}')
				];
			command.push(shellQuote(task.command));
			for (argument in task.arguments)
				command.push(shellQuote(argument));
			script.add("(\n");
			var cwd = task.cwd == null || task.cwd == "" ? Sys.getCwd() : FileSystem.fullPath(task.cwd);
			script.add('  cd ${shellQuote(cwd)} || exit 126\n');
			script.add('  exec env ${command.join(" ")}\n');
			script.add(') > ${shellQuote(stdoutPath)} 2> ${shellQuote(stderrPath)} &\n');
			script.add('pid_$index=$!\n');
		}
		for (index in 0...tasks.length) {
			var statusPath = Path.join([waveDirectory, 'status-$index']),
				pidVariable = 'pid_$index',
				statusVariable = 'status_$index',
				pidReference = "$" + pidVariable,
				statusReference = "$" + statusVariable;
			script.add('wait "$pidReference"\n');
			script.add('$statusVariable=$?\n');
			script.add('printf \'%s\\n\' "$statusReference" > ${shellQuote(statusPath)}\n');
		}
		script.add("exit 0\n");
		File.saveContent(scriptPath, script.toString());
		var launchFailure:Null<String> = null;
		try {
			run("/bin/sh", [scriptPath], waveDirectory, new Map());
		} catch (error:haxe.Exception) {
			launchFailure = Std.string(error);
		}
		for (index in 0...tasks.length) {
			var stdoutPath = Path.join([waveDirectory, 'stdout-$index']),
				stderrPath = Path.join([waveDirectory, 'stderr-$index']),
				statusPath = Path.join([waveDirectory, 'status-$index']),
				stdout = FileSystem.exists(stdoutPath) ? File.getBytes(stdoutPath) : Bytes.alloc(0),
				stderr = FileSystem.exists(stderrPath) ? File.getBytes(stderrPath) : Bytes.alloc(0),
				statusText = FileSystem.exists(statusPath) ? StringTools.trim(File.getContent(statusPath)) : "",
				status = launchFailure == null ? Std.parseInt(statusText) : 127;
			if (stdout.length > 0)
				Sys.stdout().writeBytes(stdout, 0, stdout.length);
			if (stderr.length > 0)
				Sys.stderr().writeBytes(stderr, 0, stderr.length);
			if (launchFailure != null)
				Sys.stderr().writeString(launchFailure + "\n");
			else if (status == null) {
				Sys.stderr().writeString('Process batch did not record an exit status for action ${index + 1}\n');
				status = 1;
			}
			statuses.push(status == null ? 1 : status);
		}
		Sys.stdout().flush();
		Sys.stderr().flush();
		removeWaveDirectory(waveDirectory);
		return statuses;
		#end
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
		#if (target.threaded && !eval)
		var process:Null<Process> = null,
			previousDirectory:Null<String> = null;
		launchMutex.acquire();
		try {
			var currentDirectory = Sys.getCwd();
			previousDirectory = currentDirectory;
			if (cwd != null && cwd != "") {
				var targetPath = FileSystem.fullPath(cwd),
					previousPath = FileSystem.fullPath(currentDirectory);
				if (targetPath == null || previousPath == null
					|| Path.normalize(targetPath) != Path.normalize(previousPath))
					Sys.setCwd(cwd);
			}
			process = new Process(command, arguments);
		} catch (error:haxe.Exception) {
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
		var child:Process = process;

		var stdoutBytes = emptyBytes,
			stderrBytes = emptyBytes,
			timedOut = false,
			status:Null<Int> = null;
		var readers = new Lock();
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
			Thread.create(function() {
				portable.CurrentThread.setName("haxeon.process.capture.stderr");
				finishReader(true, readStream(child.stderr));
			});
			Thread.create(function() {
				portable.CurrentThread.setName("haxeon.process.capture.stdout");
				finishReader(false, readStream(child.stdout));
			});
			var deadline = Sys.time() + timeoutSeconds, waited = 0;
			while (waited < 2) {
				var remaining = deadline - Sys.time();
				if (remaining <= 0 || !readers.wait(remaining)) {
					timedOut = true;
					try
						child.kill()
					catch (_:haxe.Exception) {}
					break;
				}
				waited++;
			}
			if (timedOut) {
				// Reap the killed direct child briefly so POSIX processes do not remain zombies while pipes drain.
				reapChild(child, 0.15);
				var drainDeadline = Sys.time() + 2.0;
				while (waited < 2) {
					var remaining = drainDeadline - Sys.time();
					if (remaining <= 0 || !readers.wait(remaining))
						break;
					waited++;
				}
			} else {
				status = try child.exitCode(false) catch (_:haxe.Exception) null;
				while (status == null) {
					var remaining = deadline - Sys.time();
					if (remaining <= 0) {
						timedOut = true;
						try
							child.kill()
						catch (_:haxe.Exception) {}
						reapChild(child, 0.15);
						break;
					}
					Sys.sleep(remaining < 0.01 ? remaining : 0.01);
					status = try child.exitCode(false) catch (_:haxe.Exception) null;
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
			Thread.create(function() {
				portable.CurrentThread.setName("haxeon.process.capture.stderr");
				stderrBytes = readStream(child.stderr);
				readers.release();
			});
			stdoutBytes = readStream(child.stdout);
			readers.wait();
			status = child.exitCode();
			try
				child.close()
			catch (_:haxe.Exception) {}
		}
		return {
			status: timedOut ? 124 : (status == null ? 1 : status),
			stdout: stdoutBytes,
			stderr: stderrBytes,
			timedOut: timedOut,
			error: timedOut ? 'Timed out after ${timeoutSeconds}s running $command' : null
		};
		#else
		var previousDirectory = Sys.getCwd();
		try {
			if (cwd != null
				&& cwd != ""
				&& Path.normalize(FileSystem.fullPath(cwd)) != Path.normalize(FileSystem.fullPath(previousDirectory)))
				Sys.setCwd(cwd);
			var process = new Process(command, arguments),
				stdoutBytes = readStream(process.stdout),
				stderrBytes = readStream(process.stderr),
				status = process.exitCode();
			process.close();
			if (Path.normalize(FileSystem.fullPath(Sys.getCwd()))
				!= Path.normalize(FileSystem.fullPath(previousDirectory)))
				Sys.setCwd(previousDirectory);
			return {
				status: status == null ? 1 : status,
				stdout: stdoutBytes,
				stderr: stderrBytes,
				timedOut: false,
				error: null
			};
		} catch (error:haxe.Exception) {
			if (Path.normalize(FileSystem.fullPath(Sys.getCwd()))
				!= Path.normalize(FileSystem.fullPath(previousDirectory)))
				Sys.setCwd(previousDirectory);
			return {
				status: 127,
				stdout: emptyBytes,
				stderr: emptyBytes,
				timedOut: false,
				error: Std.string(error)
			};
		}
		#end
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
		return {status: result.status, output: stderr.length == 0 ? stdout : stdout + stderr};
	}

	static function readStream(input:haxe.io.Input):Bytes {
		return try input.readAll() catch (_:haxe.Exception) emptyBytes;
	}

	#if (target.threaded && !eval)
	static function reapChild(child:Process, maxWaitSeconds:Float):Null<Int> {
		var code:Null<Int> = try child.exitCode(false) catch (_:haxe.Exception) null;
		if (code != null || maxWaitSeconds <= 0)
			return code;
		var deadline = Sys.time() + maxWaitSeconds;
		while (code == null) {
			var remaining = deadline - Sys.time();
			if (remaining <= 0)
				break;
			Sys.sleep(remaining < 0.01 ? remaining : 0.01);
			code = try child.exitCode(false) catch (_:haxe.Exception) null;
		}
		return code;
	}

	static function closeChild(child:Process, tryReap:Bool):Void {
		if (tryReap)
			try
				child.exitCode(false)
			catch (_:haxe.Exception) {}
		try
			child.close()
		catch (_:haxe.Exception) {}
	}

	static function restoreDirectory(previousDirectory:Null<String>):Void {
		if (previousDirectory == null || previousDirectory == "")
			return;
		try {
			var currentPath:Null<String> = try FileSystem.fullPath(Sys.getCwd()) catch (_:haxe.Exception) null;
			var previousPath:Null<String> = try FileSystem.fullPath(previousDirectory) catch (_:haxe.Exception) null;
			if (currentPath == null || previousPath == null)
				Sys.setCwd(previousDirectory);
			else if (Path.normalize(currentPath) != Path.normalize(previousPath))
				Sys.setCwd(previousDirectory);
		} catch (_:haxe.Exception) {}
	}

	static function restore(previousDirectory:Null<String>, oldEnvironment:Map<String, Null<String>>):Void {
		for (key in oldEnvironment.keys()) {
			var previous = oldEnvironment.get(key);
			try
				Sys.putEnv(key, cast previous)
			catch (_:haxe.Exception) {}
		}
		restoreDirectory(previousDirectory);
	}

	/** Hands a kept stream to the build's output, which records it as it records its own lines. */
	static function keepText(output:haxe.io.BytesOutput, error:Bool):Void {
		var text = output.getBytes().toString();
		if (StringTools.endsWith(text, "\n"))
			text = text.substr(0, text.length - 1);
		if (text == "")
			return;
		if (error)
			build.BuildOutput.error(text);
		else
			build.BuildOutput.line(text);
	}

	static function copyOutput(input:haxe.io.Input, output:Null<haxe.io.Output>, record:Bool):Void {
		try {
			var bytes = Bytes.alloc(8192),
				count = input.readBytes(bytes, 0, bytes.length);
			while (count > 0) {
				if (output != null) {
					output.writeBytes(bytes, 0, count);
					output.flush();
					if (record)
						OutputCapture.recordBytes(bytes, 0, count);
				}
				count = input.readBytes(bytes, 0, bytes.length);
			}
			if (output != null)
				output.flush();
		} catch (_:haxe.Exception) {}
	}
	#end

	#if (!target.threaded || eval)
	static function sortedKeys(environment:Map<String, String>):Array<String> {
		var result = [for (key in environment.keys()) key];
		result.sort(Reflect.compare);
		return result;
	}

	static function shellQuote(value:String):String
		return "'" + value.split("'").join("'\\''") + "'";

	static function createWaveDirectory(base:String):String {
		var parent = Path.join([base, ".haxeon", "process-waves"]);
		Directories.ensure(parent);
		while (true) {
			waveCounter++;
			var candidate = Path.join([
				parent,
				'wave-${Math.ffloor(Date.now().getTime())}-${Std.random(0x7FFFFFFF)}-$waveCounter'
			]);
			if (FileSystem.exists(candidate))
				continue;
			try {
				FileSystem.createDirectory(candidate);
				return candidate;
			} catch (_:haxe.Exception) {
				if (!FileSystem.exists(candidate))
					throw new InternalError('Could not create process wave directory $candidate');
			}
		}
		return parent;
	}

	static function removeWaveDirectory(directory:String):Void {
		for (entry in FileSystem.readDirectory(directory)) {
			var path = Path.join([directory, entry]);
			if (FileSystem.exists(path) && !FileSystem.isDirectory(path))
				FileSystem.deleteFile(path);
		}
		FileSystem.deleteDirectory(directory);
	}
	#end
}
