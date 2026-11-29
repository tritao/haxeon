package std.fs;

import haxe.Int64;
import std.bytes.Bytes;
import std.fs.FileError;
import std.fs.FileNatives;
import std.fs.FileNatives.RootHandle;
import std.fs.FileNatives.WriteMode;
import std.io.IoError;
import std.io.Reader;
import std.io.Writer;
#if wasm
import runtime.MemoryFileSystem as Memory;
#end

#if !wasm
/** The runtime's open file (native/runtime/fs.c). */
internal typedef StreamHandle = hl.Abstract<"realtime_fs_handle">;

// Bound here rather than in FileNatives, which every program reading files through sys.FileSystem loads.
@:hlNative("haxeon_runtime", "__fs_stream_open")
internal extern function streamOpen(root:Null<RootHandle>, path:String, mode:Int):Null<StreamHandle>;

@:hlNative("haxeon_runtime", "__fs_stream_read")
internal extern function streamRead(stream:StreamHandle, buffer:Bytes, offset:Int, length:Int):Int;

@:hlNative("haxeon_runtime", "__fs_stream_write")
internal extern function streamWrite(stream:StreamHandle, buffer:Bytes, offset:Int, length:Int):Bool;

@:hlNative("haxeon_runtime", "__fs_stream_seek")
internal extern function streamSeek(stream:StreamHandle, place:Bytes, origin:Int):Bool;

@:hlNative("haxeon_runtime", "__fs_stream_size")
internal extern function streamSize(stream:StreamHandle, out:Bytes):Bool;

@:hlNative("haxeon_runtime", "__fs_stream_set_length")
internal extern function streamSetLength(stream:StreamHandle, length:Bytes):Bool;

@:hlNative("haxeon_runtime", "__fs_stream_sync")
internal extern function streamSync(stream:StreamHandle):Bool;

@:hlNative("haxeon_runtime", "__fs_stream_close")
internal extern function streamClose(stream:StreamHandle):Bool;
#end

/**
 * An open file, read and written a part at a time from a position that moves with each read and write (`seek` moves
 * it too): a `Reader` and a `Writer` both. Opened by path as `Files` resolves it (`FileHandle.open`), or beneath a `Root`
 * (`root.openFile`), which fails with a `FileError`; once open, each operation fails as any stream does, with an
 * `IoError`. Using a closed handle throws; `close` it when done, or bind it `scoped`. On Wasm it is a file of the
 * session's in-memory filesystem.
 */
class FileHandle implements Reader implements Writer implements Disposable {
	#if wasm
	var full:Null<String>;
	final mode:OpenMode;
	var at:Int = 0;

	function new(full:String, mode:OpenMode) {
		this.full = full;
		this.mode = mode;
	}
	#else
	var handle:Null<StreamHandle>;
	final scratch = Bytes.alloc(8);

	function new(handle:StreamHandle)
		this.handle = handle;
	#end

	/** Opens the file `path` as `mode` says. */
	public static function open(path:Path, mode:OpenMode):Result<FileHandle, FileError>
		return openIn(null, path, mode);

	internal static function openIn(root:Null<RootHandle>, path:Path, mode:OpenMode):Result<FileHandle, FileError> {
		#if wasm
		var full = FileNatives.resolve(root, path.toString());
		if (full == null)
			return Err(FileNatives.lastError());
		var ready = switch mode {
			case Read | ReadWrite: FileNatives.read(root, path.toString()) != null;
			case Write: FileNatives.write(root, path.toString(), Bytes.alloc(0), Replace);
			case Append: FileNatives.write(root, path.toString(), Bytes.alloc(0), Append);
			case CreateNew: FileNatives.write(root, path.toString(), Bytes.alloc(0), Create);
		};
		return ready ? Ok(new FileHandle(full, mode)) : Err(FileNatives.lastError());
		#else
		var opened = streamOpen(root, path.toString(), mode.getIndex());
		return opened == null ? Err(FileNatives.lastError()) : Ok(new FileHandle(opened));
		#end
	}

	/** Reads into the range `read` checked (`Reader`), from the position, which it moves: 0 at the file's end. */
	function readRange(buffer:Bytes, offset:Int, length:Int):Result<Int, IoError> {
		#if wasm
		var read = Memory.readAt(live(), at, buffer, offset, length);
		at += read;
		return Ok(read);
		#else
		var read = streamRead(live(), buffer, offset, length);
		return read < 0 ? Err(FileNatives.lastStreamError()) : Ok(read);
		#end
	}

	/** Writes the range `write` checked (`Writer`) at the position, or at the end when opened to append, and moves it. */
	function writeRange(buffer:Bytes, offset:Int, length:Int):Result<Void, IoError> {
		#if wasm
		var full = live();
		if (mode == Read)
			return Err(IoError.Unsupported);
		var start = mode == Append ? Memory.lengthOf(full) : at;
		Memory.writeAt(full, start, buffer, offset, length);
		at = start + length;
		return Ok();
		#else
		return streamWrite(live(), buffer, offset, length) ? Ok() : Err(FileNatives.lastStreamError());
		#end
	}

	/** Moves the position `offset` bytes from `from`, answering where it is now. */
	public function seek(offset:Int64, from:SeekFrom = Start):Result<Int64, IoError> {
		#if wasm
		var base = switch from {
			case Start: 0;
			case Current: at;
			case End: Memory.lengthOf(live());
		};
		var target = Int64.add(Int64.ofInt(base), offset);
		if (target < 0 || target > Int64.ofInt(0x7fffffff))
			return Err(IoError.Io(22, "the position is outside what a file can hold here"));
		at = target.low;
		return Ok(target);
		#else
		scratch.setInt64(0, offset);
		return streamSeek(live(), scratch, from.getIndex())
			? Ok(scratch.getInt64(0)) : Err(FileNatives.lastStreamError());
		#end
	}

	/** Where the next read or write starts. */
	public function position():Result<Int64, IoError>
		return seek(0, Current);

	/** How long the file is, in bytes. */
	public function size():Result<Int64, IoError> {
		#if wasm
		return Ok(Int64.ofInt(Memory.lengthOf(live())));
		#else
		return streamSize(live(), scratch) ? Ok(scratch.getInt64(0)) : Err(FileNatives.lastStreamError());
		#end
	}

	/** Makes the file `length` bytes long, cutting it or adding zero bytes at its end; the position stays. */
	public function setLength(length:Int64):Result<Void, IoError> {
		#if wasm
		var full = live();
		if (mode == Read)
			return Err(IoError.Unsupported);
		if (length < 0 || length > Int64.ofInt(0x7fffffff))
			return Err(IoError.Io(22, "the length is outside what a file can hold here"));
		Memory.resize(full, length.low);
		return Ok();
		#else
		scratch.setInt64(0, length);
		return streamSetLength(live(), scratch) ? Ok() : Err(FileNatives.lastStreamError());
		#end
	}

	/** Waits until what was written is on the disk, as `Files.writeAtomic` does before it moves a file into place. */
	public function sync():Result<Void, IoError> {
		#if wasm
		live();
		return Ok();
		#else
		return streamSync(live()) ? Ok() : Err(FileNatives.lastStreamError());
		#end
	}

	/** Whether `close` has been called. */
	public function isClosed():Bool {
		#if wasm
		return full == null;
		#else
		return handle == null;
		#end
	}

	/**
	 * Closes the file; the handle cannot be used afterwards, and closing it again does nothing. Answers a failure the
	 * system reported as it closed (a write it could not finish).
	 */
	public function close():Result<Void, IoError> {
		#if wasm
		full = null;
		return Ok();
		#else
		var held = handle;
		handle = null;
		return held == null || streamClose(held) ? Ok() : Err(FileNatives.lastStreamError());
		#end
	}

	/** Closes the file, as `close` does, without its answer. */
	public function dispose():Void
		_ = close();

	#if wasm
	function live():String {
		var held = full;
		if (held == null)
			throw new Exception("std.fs.FileHandle is closed");
		return held;
	}
	#else
	function live():StreamHandle {
		var held = handle;
		if (held == null)
			throw new Exception("std.fs.FileHandle is closed");
		return held;
	}
	#end
}
