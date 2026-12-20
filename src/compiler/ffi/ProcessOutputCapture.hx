package compiler.ffi;

import compiler.core.InternalError;
import haxe.Timer;
import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import sys.io.Process;
import sys.thread.Lock;
import sys.thread.Thread;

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
		#if eval
		// Haxe eval can stall when both blocking Process pipes are read from separate threads.
		if (timeoutSeconds != null)
			throw new InternalError("Haxe eval process capture does not support timeouts");
		return captureSequential(command, arguments, stderrLimit);
		#else
		var process = new Process(command, arguments),
			stdoutDone = new Lock(),
			stderrDone = new Lock(),
			stdoutBytes:Null<Bytes> = null,
			stderrResult:Null<CapturedBytes> = null,
			stdoutError:Null<haxe.Exception> = null,
			stderrError:Null<haxe.Exception> = null;

		Thread.create(() -> {
			portable.CurrentThread.setName("haxeon.capture.stdout");
			try
				stdoutBytes = process.stdout.readAll()
			catch (error:haxe.Exception) {
				stdoutError = error;
				kill(process);
			}
			stdoutDone.release();
		});
		Thread.create(() -> {
			portable.CurrentThread.setName("haxeon.capture.stderr");
			try
				stderrResult = read(process.stderr, stderrLimit)
			catch (error:haxe.Exception) {
				stderrError = error;
				kill(process);
			}
			stderrDone.release();
		});

		var deadline = timeoutSeconds == null ? null : Timer.stamp() + timeoutSeconds,
			stdoutFinished = waitFor(stdoutDone, deadline),
			stderrFinished = waitFor(stderrDone, deadline),
			timedOut = !stdoutFinished || !stderrFinished;
		if (timedOut) {
			kill(process);
			if (!stdoutFinished)
				stdoutDone.wait();
			if (!stderrFinished)
				stderrDone.wait();
		}

		var exitCode:Null<Int>;
		try
			exitCode = process.exitCode()
		catch (error:haxe.Exception) {
			process.close();
			throw error;
		}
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
		#end
	}

	#if eval
	static function captureSequential(command:String, arguments:Array<String>,
			stderrLimit:Null<Int>):ProcessCaptureResult {
		var process = new Process(command, arguments),
			stdoutBytes:Null<Bytes> = null,
			stderrResult:Null<CapturedBytes> = null,
			exitCode:Null<Int> = null;
		try {
			stdoutBytes = process.stdout.readAll();
			stderrResult = read(process.stderr, stderrLimit);
			exitCode = process.exitCode();
		} catch (error:haxe.Exception) {
			kill(process);
			process.close();
			throw new InternalError('Could not capture output from "$command": $error');
		}
		process.close();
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
	#end

	static function read(input:haxe.io.Input, limit:Null<Int>):CapturedBytes {
		var chunk = Bytes.alloc(16 * 1024),
			captured = new BytesBuffer(),
			capturedLength = 0,
			truncated = false;
		while (true) {
			var length = try input.readBytes(chunk, 0, chunk.length) catch (_:haxe.io.Eof) -1;
			if (length < 0)
				break;
			if (length == 0)
				throw new InternalError("a read of the process output returned no bytes, as a read that would block does");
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

	static function waitFor(lock:Lock, deadline:Null<Float>):Bool {
		if (deadline == null) {
			lock.wait();
			return true;
		}
		var remaining = deadline - Timer.stamp();
		return remaining > 0 && lock.wait(remaining);
	}

	static function kill(process:Process):Void {
		try
			process.kill()
		catch (_:haxe.Exception) {}
	}
}
