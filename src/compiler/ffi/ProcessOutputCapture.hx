package compiler.ffi;

import compiler.core.InternalError;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.io.Reader;
import std.process.Child;
import std.process.Command;
import std.thread.Semaphore;
import std.thread.Thread;
import std.time.Clock;

private typedef CapturedBytes = {
	final bytes:Bytes;
	final truncated:Bool;
}

typedef ProcessCaptureResult = {
	final stdout:String;
	final stderr:String;
	final stderrTruncated:Bool;
	final exitCode:Int;
}

/** Captures both subprocess streams, optionally capping retained diagnostic text. */
class ProcessOutputCapture {
	public static inline final defaultDiagnosticLimit = 64 * 1024;

	public static function capture(command:String, arguments:Array<String>, stderrLimit:Null<Int>,
			?timeoutSeconds:Float):ProcessCaptureResult {
		if (stderrLimit != null && stderrLimit < 0)
			throw new InternalError("Process stderr limit cannot be negative");
		if (timeoutSeconds != null && timeoutSeconds <= 0)
			throw new InternalError("Process timeout must be positive");
		var process = switch new Command(command).args(arguments).stdin(Pipe).stdout(Pipe).stderr(Pipe).spawn() {
			case Ok(child): child;
			case Err(error): throw Exception('Process creation failure : $command: ${error.describe()}');
		};
		var output = process.stdout, errors = process.stderr;
		if (output == null || errors == null)
			throw Exception("Process creation failure : the streams were not piped");
		var stdoutDone = new Semaphore(),
			stderrDone = new Semaphore(),
			stdoutBytes:Null<Bytes> = null,
			stderrResult:Null<CapturedBytes> = null,
			stdoutError:Null<Exception> = null,
			stderrError:Null<Exception> = null;

		Thread.spawn("haxeon.capture.stdout", () -> {
			try
				stdoutBytes = read(output, null).bytes
			catch (error:Exception) {
				stdoutError = error;
				kill(process);
			}
			stdoutDone.release();
		});
		Thread.spawn("haxeon.capture.stderr", () -> {
			try
				stderrResult = read(errors, stderrLimit)
			catch (error:Exception) {
				stderrError = error;
				kill(process);
			}
			stderrDone.release();
		});

		var deadline = timeoutSeconds == null ? null : Clock.unixTime() + timeoutSeconds,
			stdoutFinished = waitFor(stdoutDone, deadline),
			stderrFinished = waitFor(stderrDone, deadline),
			timedOut = !stdoutFinished || !stderrFinished;
		if (timedOut) {
			kill(process);
			if (!stdoutFinished)
				stdoutDone.acquire();
			if (!stderrFinished)
				stderrDone.acquire();
		}

		var exitCode:Null<Int> = switch process.wait() {
			case Ok(Exited(code)): code;
			case Ok(Signaled(signal)): 128 + signal;
			case Err(error):
				process.close();
				throw Exception("Process wait failure : " + error.describe());
		};
		process.close();

		if (timedOut)
			throw new InternalError('Process "$command" timed out after $timeoutSeconds seconds');
		if (stdoutError != null)
			throw new InternalError('Could not read stdout from "$command": $stdoutError');
		if (stderrError != null)
			throw new InternalError('Could not read stderr from "$command": $stderrError');
		if (stdoutBytes == null || stderrResult == null || exitCode == null)
			throw new InternalError('Process "$command" completed without returning all captured output');

		var resolvedExitCode:Int = exitCode;
		return {
			stdout: stdoutBytes.toString(),
			stderr: stderrResult.bytes.toString(),
			stderrTruncated: stderrResult.truncated,
			exitCode: resolvedExitCode
		};
	}

	static function read(input:Reader, limit:Null<Int>):CapturedBytes {
		var chunk = Bytes.alloc(16 * 1024),
			captured = new BytesBuffer(),
			capturedLength = 0,
			truncated = false;
		while (true) {
			var length = switch input.read(chunk) {
				case Ok(count): count;
				case Err(error): throw Exception(error.describe());
			}
			if (length == 0)
				break;
			if (limit == null) {
				captured.addBytes(chunk, 0, length);
				continue;
			}
			var remaining = limit - capturedLength;
			if (remaining > 0) {
				var retained = length < remaining ? length : remaining;
				captured.addBytes(chunk, 0, retained);
				capturedLength += retained;
				if (retained < length)
					truncated = true;
			} else
				truncated = true;
		}
		return {bytes: captured.getBytes(), truncated: truncated};
	}

	static function waitFor(done:Semaphore, deadline:Null<Float>):Bool {
		if (deadline == null) {
			done.acquire();
			return true;
		}
		var remaining = deadline - Clock.unixTime();
		return remaining > 0 && done.tryAcquire(remaining);
	}

	static function kill(process:Child):Void {
		try
			process.kill()
		catch (_:Exception) {}
	}
}
