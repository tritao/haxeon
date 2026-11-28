package std.io;

import std.bytes.Bytes;
import std.fs.FileError;
import std.fs.FileNatives;

#if !wasm
@:hlNative("haxeon_runtime", "__fs_standard_read")
internal extern function standardRead(buffer:Bytes, offset:Int, length:Int):Int;

@:hlNative("haxeon_runtime", "__fs_standard_write")
internal extern function standardWrite(stream:Int, buffer:Bytes, offset:Int, length:Int):Bool;

@:hlNative("haxeon_runtime", "__fs_standard_flush")
internal extern function standardFlush(stream:Int):Bool;
#end

/**
 * The process's standard streams: its input, output and error, as the system or the parent process connected them. A
 * terminal, a pipe or a file, each fails as a file does, with a `FileError`. What the output and error streams are
 * written goes in order with `Sys.print` and `trace`, which write the output too; the output holds bytes back until
 * `flush`, a newline on a terminal, or the program's end. On Wasm the output and error go to the host, which hands them
 * on a line at a time, and reading the input answers `Unsupported`.
 */
class Standard {
	static var inputStream:Null<Reader<FileError>>;
	static var outputStream:Null<Writer<FileError>>;
	static var errorStream:Null<Writer<FileError>>;

	/** The standard input. A read answers what has arrived, waiting for something when nothing has. */
	public static function input():Reader<FileError> {
		var stream = inputStream;
		if (stream == null) {
			stream = new StandardInput();
			inputStream = stream;
		}
		return stream;
	}

	/** The standard output. */
	public static function output():Writer<FileError> {
		var stream = outputStream;
		if (stream == null) {
			stream = new StandardOutput(1);
			outputStream = stream;
		}
		return stream;
	}

	/** The standard error. */
	public static function error():Writer<FileError> {
		var stream = errorStream;
		if (stream == null) {
			stream = new StandardOutput(2);
			errorStream = stream;
		}
		return stream;
	}
}

private class StandardInput extends Reader<FileError> {
	public function new() {}

	function readRange(buffer:Bytes, offset:Int, length:Int):Result<Int, FileError> {
		#if wasm
		return Err(Unsupported);
		#else
		var read = standardRead(buffer, offset, length);
		return read < 0 ? Err(FileNatives.lastError()) : Ok(read);
		#end
	}
}

/** Standard output (`stream` 1) or error (2). */
private class StandardOutput extends Writer<FileError> {
	final stream:Int;

	#if wasm
	/** The end of a character the last write began and did not finish: the host takes text, a character whole. */
	var pending = Bytes.alloc(0);
	#end

	public function new(stream:Int)
		this.stream = stream;

	function writeRange(buffer:Bytes, offset:Int, length:Int):Result<Void, FileError> {
		#if wasm
		var bytes = Bytes.alloc(pending.length + length);
		bytes.blit(0, pending, 0, pending.length);
		bytes.blit(pending.length, buffer, offset, length);
		var whole = wholeCharacters(bytes);
		if (whole > 0)
			haxeon.wasm.HaxeonHost.write_output(bytes.getString(0, whole), stream - 1);
		pending = bytes.sub(whole, bytes.length - whole);
		return Ok();
		#else
		return standardWrite(stream, buffer, offset, length) ? Ok() : Err(FileNatives.lastError());
		#end
	}

	override public function flush():Result<Void, FileError> {
		#if wasm
		if (pending.length > 0)
			haxeon.wasm.HaxeonHost.write_output(pending.toString(), stream - 1);
		pending = Bytes.alloc(0);
		haxeon.wasm.HaxeonHost.flush_output(stream - 1);
		return Ok();
		#else
		return standardFlush(stream) ? Ok() : Err(FileNatives.lastError());
		#end
	}

	#if wasm
	/** How many of `bytes`' UTF-8 bytes end with a whole character: all but a last character still to come. */
	static function wholeCharacters(bytes:Bytes):Int {
		var at = bytes.length - 1, floor = bytes.length - 4;
		while (at >= 0 && at > floor && (bytes.get(at) & 0xC0) == 0x80)
			at--;
		if (at < 0 || at <= floor)
			return bytes.length;
		var lead = bytes.get(at);
		var size = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1;
		return at + size > bytes.length ? at : bytes.length;
	}
	#end
}
