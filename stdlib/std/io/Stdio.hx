package std.io;

import std.bytes.Bytes;
#if !wasm
import std.fs.FileNatives;
#end

#if !wasm
@:hlNative("haxeon_runtime", "__fs_standard_read")
internal extern function standardRead(buffer:Bytes, offset:Int, length:Int):Int;

@:hlNative("haxeon_runtime", "__fs_standard_write")
internal extern function standardWrite(stream:Int, buffer:Bytes, offset:Int, length:Int):Bool;

@:hlNative("haxeon_runtime", "__fs_standard_flush")
internal extern function standardFlush(stream:Int):Bool;

@:hlNative("haxeon_runtime", "__fs_standard_binary")
internal extern function standardBinary():Void;
#end

/**
 * The process's standard streams, `stdin`, `stdout` and `stderr`, as the system or the parent process connected them: a
 * terminal, a pipe or a file, each failing as any stream does, with an `IoError` (`Closed` when the other end of a pipe is
 * gone). What the output and error streams are written goes in order with `Sys.print` and `trace`, which write the
 * output too; the output holds bytes back until `flush`, a newline on a terminal, a read of the input, or the program's
 * end. On Wasm the output and error bytes go to the host as they are written, and reading the input answers `Unsupported`.
 */
@:threadSafe
class Stdio {
	/*
	 * Each stream is made the first time it is asked for, under `lock`, so threads asking at once (the CLI forwards a tool's
	 * output to stderr from one) get the one stream. Not made at startup: a static's initializer runs in every program that
	 * loads the class, and keeps everything the stream's methods reach, the input's reader among them, in every program
	 * that prints.
	 */
	static final lock = std.thread.Mutex();
	static var inputStream:Null<Reader>;
	static var outputStream:Null<Writer>;
	static var errorStream:Null<Writer>;

	/** The standard input. A read answers what has arrived, waiting for something when nothing has. */
	public static function stdin():Reader {
		lock.acquire();
		var stream = inputStream;
		if (stream == null) {
			stream = StandardInput();
			inputStream = stream;
		}
		lock.release();
		return stream;
	}

	/** The standard output. */
	public static function stdout():Writer {
		lock.acquire();
		var stream = outputStream;
		if (stream == null) {
			stream = StandardOutput(1);
			outputStream = stream;
		}
		lock.release();
		return stream;
	}

	/** The standard error. */
	public static function stderr():Writer {
		lock.acquire();
		var stream = errorStream;
		if (stream == null) {
			stream = StandardOutput(2);
			errorStream = stream;
		}
		lock.release();
		return stream;
	}

	/**
	 * Makes the standard input and output carry bytes unchanged, for a protocol framed by byte counts. On Windows they
	 * otherwise translate line ends, writing "\n" as "\r\n" and reading "\r\n" as "\n"; elsewhere they always carry bytes
	 * unchanged, as on Wasm, where they are the host's. Call it before the first read or write.
	 */
	public static function setBinary():Void {
		#if !wasm
		standardBinary();
		#end
	}
}

private class StandardInput implements Reader {
	public function new() {}

	function readRange(buffer:Bytes, offset:Int, length:Int):Result<Int, IoError> {
		#if wasm
		return Err(Unsupported);
		#else
		var read = standardRead(buffer, offset, length);
		return read < 0 ? Err(FileNatives.lastStreamError()) : Ok(read);
		#end
	}
}

/** Standard output (`stream` 1) or error (2). */
private class StandardOutput implements Writer {
	final stream:Int;

	public function new(stream:Int)
		this.stream = stream;

	function writeRange(buffer:Bytes, offset:Int, length:Int):Result<Void, IoError> {
		#if wasm
		if (length > 0)
			runtime.wasm.HaxeonHost.write_bytes(Bytes.view(buffer, offset, length), stream - 1);
		return Ok();
		#else
		return standardWrite(stream, buffer, offset, length) ? Ok() : Err(FileNatives.lastStreamError());
		#end
	}

	public function flush():Result<Void, IoError> {
		#if wasm
		runtime.wasm.HaxeonHost.flush_output(stream - 1);
		return Ok();
		#else
		return standardFlush(stream) ? Ok() : Err(FileNatives.lastStreamError());
		#end
	}
}
