package sys.io;

import haxe.io.Bytes;
import std.fs.FileHandle;
import std.io.IoError;
import std.io.Writer;

/**
 * A writable stream, as Haxe's API has it: a file `File.write`, `File.append` or `File.update` opened, over a
 * `std.fs.FileHandle`, or the standard output or error (`Sys.stdout()`, `Sys.stderr()`), over `std.io.Stdio`. A file
 * holds nothing back: each write reaches it, so a file left unclosed loses nothing, and many single bytes are better
 * gathered in a `haxe.io.BytesBuffer` first. A failed write throws `haxe.io.Error.Custom` holding the `std.io.IoError`.
 */
@:noWarning("throw-non-exception")
class FileOutput extends haxe.io.Output {
	final sink:Writer;

	/** The file, for `tell`, `seek` and `close`; the standard streams have none. */
	final file:Null<FileHandle>;

	final single = Bytes.alloc(1);

	internal function new(sink:Writer, file:Null<FileHandle>) {
		this.sink = sink;
		this.file = file;
	}

	override public function writeByte(c:Int):Void {
		single.set(0, c);
		check(sink.write(single));
	}

	override public function writeBytes(s:Bytes, pos:Int, len:Int):Int {
		if (pos < 0 || len < 0 || pos > s.length - len)
			throw new haxe.io.IoException(haxe.io.Error.OutsideBounds);
		check(sink.write(s, pos, len));
		return len;
	}

	override public function flush():Void
		check(sink.flush());

	/** Closes a file; closing the standard output or error only flushes it. */
	override public function close():Void {
		var held = file;
		check(held == null ? sink.flush() : held.close());
	}

	/** The write position, in bytes from the start of the file. */
	public function tell():Int
		return check(opened().position()).low;

	/** Moves the write position to `p` bytes from where `pos` says. */
	public function seek(p:Int, pos:FileSeek):Void
		_ = check(opened().seek(p, switch pos {
			case SeekBegin: Start;
			case SeekCur: Current;
			case SeekEnd: End;
		}));

	function opened():FileHandle {
		var held = file;
		if (held == null)
			throw new Exception("The standard streams have no position");
		return held;
	}

	static function check<T>(result:Result<T, IoError>):T
		return switch result {
			case Ok(value): value;
			case Err(error): throw new haxe.io.IoException(haxe.io.Error.Custom(error));
		}
}
