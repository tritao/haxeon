package std.fs;

import std.bytes.Bytes;
import std.fs.FileNatives;
import std.io.IoError;

#if !wasm
@:hlNative("haxeon_runtime", "__store_map")
internal extern function nativeMap(path:String):Null<Bytes>;

@:hlNative("haxeon_runtime", "__store_unmap")
internal extern function nativeUnmap(bytes:Bytes):Void;

@:hlNative("haxeon_runtime", "__store_evict")
internal extern function nativeEvict(bytes:Bytes, offset:Int, length:Int):Void;

@:hlNative("haxeon_runtime", "__store_advise")
internal extern function nativeAdvise(bytes:Bytes, access:Int):Void;
#end

/**
 * A regular file's bytes, read where the system maps them rather than copied into the program's memory: a page is read when
 * it is first touched, and the system may drop it again when memory is short. For a large file read in parts or by several
 * processes; `Files.read` is simpler for a small one.
 *
 * `view()` gives a `MappedView`, which reads the mapping and cannot be stored, so `dispose` unmaps the file at once.
 * `bytes()` gives `Bytes`, for what takes them, which may be kept: after it, `dispose` gives the pages back, and the file is
 * unmapped once the collector finds that nothing holds those bytes.
 *
 * The mapping is read-only: writing to its `Bytes` stops the program. A file another program shortens while it is mapped
 * stops it too when a page past the new end is read, so map files that are replaced (`Files.writeAtomic`), not rewritten in
 * place. A file must be smaller than 2 GiB. On Wasm the file is read into memory instead, with the same results.
 *
 * It belongs to one thread. Using it, or a view of it, after `dispose` throws.
 */
class MappedFile implements Disposable {
	/** The mapping, or null once disposed. */
	var mapped:Null<Bytes>;

	/** Whether `bytes` gave the mapping out, so that something may hold it. */
	var shared = false;

	/** The file's size in bytes, when it was mapped. */
	public final length:Int;

	function new(mapped:Bytes) {
		this.mapped = mapped;
		length = mapped.length;
	}

	/**
	 * Maps the regular file `path` to read it; an empty one has no bytes. `Io` with the system's code and message when it is
	 * missing, a directory, too large, or may not be read.
	 */
	public static function openRead(path:Path):Result<MappedFile, IoError> {
		#if wasm
		var read = FileNatives.read(null, path.toString());
		if (read == null)
			return Err(switch FileNatives.lastError() {
				case Io(code, message): IoError.Io(code, message);
				case Unsupported: IoError.Unsupported;
				case error: IoError.Io(0, error.describe());
			});
		return Ok(MappedFile(read));
		#else
		var mapping = nativeMap(path.toString());
		return mapping == null ? Err(FileNatives.lastStreamError()) : Ok(MappedFile(mapping));
		#end
	}

	/** The whole file, or `count` bytes of it from `offset`, to read in place. A range outside the file throws. */
	public function view(offset:Int = 0, ?count:Int):MappedView {
		live();
		var size = count ?? length - offset;
		if (offset < 0 || size < 0 || offset > length - size)
			outsideFile();
		return MappedView(this, offset, size);
	}

	/**
	 * The whole file as `Bytes`, without a copy, which may be kept: they stay readable after `dispose`, which then leaves it to
	 * the collector to unmap the file.
	 */
	public function bytes():Bytes {
		shared = true;
		return live();
	}

	/** Says that the file will be read from start to end, so the system reads further ahead. */
	public function adviseSequential():Void
		advise(1);

	/** Says that the file will be read here and there, so the system reads nothing ahead. */
	public function adviseRandom():Void
		advise(2);

	/**
	 * Takes the pages holding `count` bytes from `offset`, the whole file by default, out of the program's resident memory now.
	 * They stay readable: the next read of a page brings it back. A range outside the file throws.
	 */
	public function evict(offset:Int = 0, ?count:Int):Void {
		var held = live(), size = count ?? length - offset;
		if (offset < 0 || size < 0 || offset > length - size)
			outsideFile();
		#if !wasm
		nativeEvict(held, offset, size);
		#end
	}

	/** Whether `dispose` was called. */
	@:noGc public function isDisposed():Bool
		return mapped == null;

	/**
	 * Gives the file back: unmaps it now or, when `bytes` gave it out, takes its pages out of resident memory now and lets the
	 * collector unmap it. Disposing of it again does nothing.
	 */
	public function dispose():Void {
		var held = mapped;
		mapped = null;
		#if !wasm
		if (held == null)
			return;
		if (shared)
			nativeEvict(held, 0, length);
		else
			nativeUnmap(held);
		#end
	}

	/** The mapping; throws once disposed. */
	@:noGc internal function live():Bytes {
		var held = mapped;
		if (held == null)
			disposedFile();
		return held;
	}

	function advise(access:Int):Void {
		var held = live();
		#if !wasm
		nativeAdvise(held, access);
		#end
	}
}

/**
 * `length` bytes of a `MappedFile`, read in place as `Bytes` are: positions count from the view's start, numbers are
 * little-endian, and a position or range outside the view throws, as does any read once the file is disposed. Making or
 * slicing one copies nothing. A borrowed view: it stays in locals, arguments and results, and cannot be stored, converted to
 * `Dynamic` or returned past a `scoped` file.
 */
@:borrowedView
struct MappedView {
	/** The file it reads. */
	final file:MappedFile;

	/** Where in the file it starts. */
	final offset:Int;

	/** The number of bytes. */
	public final length:Int;

	@:noGc internal function new(file:MappedFile, offset:Int, length:Int) {
		this.file = file;
		this.offset = offset;
		this.length = length;
	}

	/** The byte at `position`. */
	@:noGc public inline function get(position:Int):Int
		return file.live().get(at(position, 1));

	/** The unsigned 16-bit integer at `position`. */
	@:noGc public inline function getUInt16(position:Int):Int
		return file.live().getUInt16(at(position, 2));

	/** The 32-bit integer at `position`. */
	@:noGc public inline function getInt32(position:Int):Int
		return file.live().getInt32(at(position, 4));

	/** The 64-bit integer at `position`. */
	@:noGc public inline function getInt64(position:Int):Int64
		return file.live().getInt64(at(position, 8));

	/** The 32-bit float at `position`. */
	@:noGc public inline function getFloat(position:Int):Float
		return file.live().getFloat(at(position, 4));

	/** The 64-bit float at `position`. */
	@:noGc public inline function getDouble(position:Int):Float
		return file.live().getDouble(at(position, 8));

	/** The text the `count` bytes from `position` are in UTF-8. */
	public inline function getString(position:Int, count:Int):String
		return file.live().getString(at(position, count), count);

	/** The `count` bytes from `position`, to the end by default, as a view of the same file. */
	public inline function slice(position:Int, ?count:Int):MappedView {
		var size = count ?? length - position;
		return MappedView(file, at(position, size), size);
	}

	/** Copies `count` bytes from `position` to `targetPosition` of `target`. */
	@:noGc public inline function copyTo(position:Int, target:Bytes, targetPosition:Int, count:Int):Void
		target.blit(targetPosition, file.live(), at(position, count), count);

	/** A copy of the bytes, which outlives the file. */
	public inline function toBytes():Bytes
		return file.live().sub(offset, length);

	/** Where in the file `count` bytes from `position` of the view start; throws when they are not all inside it. */
	@:noGc inline function at(position:Int, count:Int):Int {
		if (position < 0 || count < 0 || position > length - count)
			outsideFile();
		return offset + position;
	}
}

/** What a mapped file throws for a position or range outside it or its view, a misuse. */
@:noReturn @:noGc internal function outsideFile():Void
	throw Exception("the position or range is outside the mapped file or its view");

/** What a mapped file throws when it is used after `dispose`, a misuse. */
@:noReturn @:noGc internal function disposedFile():Void
	throw Exception("the mapped file is disposed");
