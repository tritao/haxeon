package portable;

import haxe.io.Bytes;

/**
 * Host bindings for the persisted query store (`native/runtime/store.c` and file locks): kept in `lib/portable` so `src/` binds
 * no natives and names no `hl.*` types.
 */
class StoreNatives {
	#if hl
	public static inline function checksumRounds(lanes:Bytes, input:Bytes, offset:Int, length:Int):Void
		nativeRounds(lanes.getData(), input.getData(), offset, length);

	public static inline function checksumEnd(lanes:Bytes, tail:Bytes, rest:Int, total:Int, output:Bytes):Void
		nativeEnd(lanes.getData(), tail.getData(), rest, total, output.getData());

	public static inline function checksumFile(path:String, output:Bytes):Bool
		return nativeFile(path, output.getData());

	@:hlNative("haxeon_runtime", "__store_checksum_rounds")
	static function nativeRounds(lanes:hl.Bytes, input:hl.Bytes, offset:Int, length:Int):Void {}

	@:hlNative("haxeon_runtime", "__store_checksum_end")
	static function nativeEnd(lanes:hl.Bytes, tail:hl.Bytes, rest:Int, total:Int, output:hl.Bytes):Void {}

	@:hlNative("haxeon_runtime", "__store_file_checksum")
	static function nativeFile(path:String, output:hl.Bytes):Bool
		return false;
	#end

	#if (haxeon && hl)
	public static inline function map(path:String):Null<Bytes>
		return nativeMap(path);

	public static inline function mappedBytes():Float
		return nativeMappedBytes();

	@:hlNative("haxeon_runtime", "__store_map")
	static function nativeMap(path:String):Null<Bytes>
		return null;

	@:hlNative("haxeon_runtime", "__store_mapped_bytes")
	static function nativeMappedBytes():Float
		return 0;
	#end

	/** Tries to take the exclusive lock of `path` without waiting; returns its release, or null when another process holds it. */
	public static function tryLock(path:String):Null<Void->Void> {
		#if haxeon
		return switch std.fs.FileLock.tryAcquire(std.fs.Path.of(path)) {
			case Ok(lock) if (lock != null): () -> lock.release();
			case _: null;
		};
		#elseif hl
		var held = nativeLockTry(path);
		return held == null ? null : () -> nativeLockRelease(held);
		#else
		return () -> {};
		#end
	}

	#if (hl && !haxeon)
	@:hlNative("haxeon_runtime", "__fs_lock_try")
	static function nativeLockTry(path:String):Null<hl.Abstract<"realtime_file_lock">>
		return null;

	@:hlNative("haxeon_runtime", "__fs_lock_release")
	static function nativeLockRelease(lock:hl.Abstract<"realtime_file_lock">):Void {}
	#end
}
