package sys.io;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import haxe.io.Eof;
import std.fs.FileHandle;
import std.io.IoError;
import std.io.Reader;

/**
 * A readable stream, as Haxe's API has it: a file `File.read` opened, over a `std.fs.FileHandle`, or the standard input
 * (`Sys.stdin()`), over `std.io.Stdio.stdin()`. It reads ahead into a buffer of its own, so `readByte` and
 * `readLine` cost a system call per buffer rather than per byte. A failed read throws `haxe.io.Error.Custom` holding
 * the `std.io.IoError`.
 */
@:noWarning("throw-non-exception")
class FileInput extends haxe.io.Input {
	final source:Reader;

	/** The file, for `tell`, `seek` and `close`; the standard input has none. */
	final file:Null<FileHandle>;

	final buffer = Bytes.alloc(16384);

	/** What was read ahead and not yet taken: `buffer`'s bytes from `start` to `end`. */
	var start = 0;

	var end = 0;

	/** Whether a read has reached the source's end. */
	var ended = false;

	internal function new(source:Reader, file:Null<FileHandle>) {
		this.source = source;
		this.file = file;
	}

	override public function readByte():Int {
		if (start == end && !fill())
			throw new Eof();
		return buffer.get(start++);
	}

	override public function readBytes(s:Bytes, pos:Int, len:Int):Int {
		if (pos < 0 || len < 0 || pos > s.length - len)
			throw new haxe.io.IoException(haxe.io.Error.OutsideBounds);
		if (len == 0)
			return 0;
		if (start == end) {
			// A read as long as the buffer goes straight into the caller's bytes.
			if (len >= buffer.length) {
				var count = take(s, pos, len);
				if (count == 0)
					throw new Eof();
				return count;
			}
			if (!fill())
				throw new Eof();
		}
		var count = end - start < len ? end - start : len;
		s.blit(pos, buffer, start, count);
		start += count;
		return count;
	}

	/** A line without its "\n" or "\r\n"; throws `haxe.io.Eof` when nothing is left. */
	override public function readLine():String {
		var line:Null<BytesBuffer> = null;
		while (true) {
			if (start == end && !fill()) {
				if (line == null)
					throw new Eof();
				var rest = line.getBytes();
				return trimmed(rest, 0, rest.length);
			}
			var at = start;
			while (at < end && buffer.get(at) != "\n".code)
				at++;
			var found = at < end;
			if (found && line == null) {
				var text = trimmed(buffer, start, at - start);
				start = at + 1;
				return text;
			}
			var held = line == null ? new BytesBuffer() : line;
			held.addBytes(buffer, start, at - start);
			start = found ? at + 1 : at;
			if (found) {
				var whole = held.getBytes();
				return trimmed(whole, 0, whole.length);
			}
			line = held;
		}
	}

	/** Closes a file; closing the standard input does nothing. */
	override public function close():Void {
		var held = file;
		if (held != null)
			check(held.close());
	}

	/** Whether a read has reached the end of the source, with nothing read ahead left to take. */
	public function eof():Bool
		return ended && start == end;

	/** The read position, in bytes from the start of the file. */
	public function tell():Int
		return check(opened().position()).low - (end - start);

	/** Moves the read position to `p` bytes from where `pos` says. */
	public function seek(p:Int, pos:FileSeek):Void {
		var handle = opened();
		switch pos {
			case SeekBegin:
				check(handle.seek(p, Start));
			case SeekCur:
				check(handle.seek(p - (end - start), Current));
			case SeekEnd:
				check(handle.seek(p, End));
		}
		start = 0;
		end = 0;
		ended = false;
	}

	/** Reads ahead into the empty buffer: whether anything was left to read. */
	function fill():Bool {
		start = 0;
		end = take(buffer, 0, buffer.length);
		return end > 0;
	}

	function take(into:Bytes, offset:Int, length:Int):Int {
		var count = check(source.read(into, offset, length));
		if (count == 0)
			ended = true;
		return count;
	}

	function opened():FileHandle {
		var held = file;
		if (held == null)
			throw new Exception("The standard input has no position");
		return held;
	}

	static function check<T>(result:Result<T, IoError>):T
		return switch result {
			case Ok(value): value;
			case Err(error): throw new haxe.io.IoException(haxe.io.Error.Custom(error));
		}

	/** The line of `length` bytes from `offset`, without a "\r" ending it. */
	static function trimmed(bytes:Bytes, offset:Int, length:Int):String
		return bytes.getString(offset, length > 0 && bytes.get(offset + length - 1) == "\r".code ? length - 1 : length);
}
