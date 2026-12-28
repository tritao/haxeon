package portable;

import haxe.io.Bytes;

/**
 * Host bindings for the persisted query store (`native/runtime/store.c` and file locks): kept in `lib/portable` so `src/` binds
 * no natives and names no `hl.*` types.
 */
class StoreNatives {
	#if hl
	/** Feeds `length` bytes of `input` starting at `offset` into the streaming checksum `lanes`. */
	public static inline function checksumRounds(lanes:Bytes, input:Bytes, offset:Int, length:Int):Void
		nativeRounds(lanes.getData(), input.getData(), offset, length);

	/** Finalizes the streaming checksum `lanes` with the remaining `rest` bytes of `tail` into `output`. */
	public static inline function checksumEnd(lanes:Bytes, tail:Bytes, rest:Int, total:Int, output:Bytes):Void
		nativeEnd(lanes.getData(), tail.getData(), rest, total, output.getData());

	/** Writes the checksum of the file at `path` into `output`; returns whether the file was read. */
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

	#if hl
	/** Memory-maps the store file at `path` as read-only bytes, or returns null when it cannot be mapped (e.g. empty or missing). */
	public static inline function map(path:String):Null<Bytes> {
		#if haxeon
		return nativeMap(path);
		#else
		var mapping = nativeMapRaw(path);
		return mapping == null ? null : new MappedBytes(mapping, nativeMappingData(mapping),
			nativeMappingSize(mapping));
		#end
	}

	/** Total bytes currently held by active store memory mappings in this process. */
	public static inline function mappedBytes():Float
		return nativeMappedBytes();

	/** Takes the pages of every mapped store file out of resident memory now; a read of one brings it back. */
	public static inline function evictMapped():Void
		nativeEvictAll();

	@:hlNative("haxeon_runtime", "__store_evict_all")
	static function nativeEvictAll():Void {}

	@:hlNative("haxeon_runtime", "__store_mapped_bytes")
	static function nativeMappedBytes():Float
		return 0;
	#end

	/** Deterministically releases a store memory mapping backing `bytes` (safe no-op for non-mapped bytes or non-HL targets). */
	public static function unmap(bytes:Null<Bytes>):Void {
		#if hl
		if (bytes == null)
			return;
		#if haxeon
		nativeUnmap(bytes);
		#else
		if (Std.isOfType(bytes, MappedBytes))
			nativeUnmapRaw((cast bytes:MappedBytes).owner);
		#end
		#end
	}

	#if (haxeon && hl)
	@:hlNative("haxeon_runtime", "__store_map")
	static function nativeMap(path:String):Null<Bytes>
		return null;

	@:hlNative("haxeon_runtime", "__store_unmap")
	static function nativeUnmap(bytes:Bytes):Void {}
	#elseif hl
	@:hlNative("haxeon_runtime", "__store_map_raw")
	static function nativeMapRaw(path:String):Null<hl.Abstract<"store_mapping">>
		return null;

	@:hlNative("haxeon_runtime", "__store_unmap_raw")
	static function nativeUnmapRaw(mapping:hl.Abstract<"store_mapping">):Void {}

	@:hlNative("haxeon_runtime", "__store_mapping_data")
	static function nativeMappingData(mapping:hl.Abstract<"store_mapping">):hl.Bytes
		return null;

	@:hlNative("haxeon_runtime", "__store_mapping_size")
	static function nativeMappingSize(mapping:hl.Abstract<"store_mapping">):Int
		return 0;
	#end

	/** Tries to take the exclusive lock of `path` without waiting; returns its release, or null when another process holds it. */
	public static function tryLock(path:String):Null<Void->Void> {
		#if (haxeon && !wasm)
		return switch std.fs.FileLock.tryAcquire(std.fs.Path.of(path)) {
			case Ok(lock) if (lock != null):
				final held = lock;
				() -> held.release();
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
	static function nativeLockTry(path:String):Null<hl.Abstract<"hx_file_lock">>
		return null;

	@:hlNative("haxeon_runtime", "__fs_lock_release")
	static function nativeLockRelease(lock:hl.Abstract<"hx_file_lock">):Void {}
	#end
}

#if (hl && !haxeon)
/** Read-only `haxe.io.Bytes` backed by a GC-finalized `store_mapping` handle (`native/runtime/store.c`). */
private class MappedBytes extends Bytes {
	public final owner:hl.Abstract<"store_mapping">;

	public function new(owner:hl.Abstract<"store_mapping">, data:hl.Bytes, length:Int) {
		super(data, length);
		this.owner = owner;
	}
}
#end
