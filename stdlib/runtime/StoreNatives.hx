package runtime;

#if wasm
#error "runtime.StoreNatives is not available on Wasm: it maps files of the host"
#end
import std.bytes.Bytes;

/**
 * The runtime's half of the compiler's query store (`native/runtime/store.c`): checksums of its segments, and its files mapped as
 * `Bytes` that keep the mapping alive. A program maps a file with `std.fs.MappedFile`.
 */
class StoreNatives {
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
	static extern function nativeRounds(lanes:RawBytes, input:RawBytes, offset:Int, length:Int):Void;

	@:hlNative("haxeon_runtime", "__store_checksum_end")
	static extern function nativeEnd(lanes:RawBytes, tail:RawBytes, rest:Int, total:Int, output:RawBytes):Void;

	@:hlNative("haxeon_runtime", "__store_file_checksum")
	static extern function nativeFile(path:String, output:RawBytes):Bool;

	/** Memory-maps the store file at `path` as read-only bytes, or returns null when it cannot be mapped (e.g. empty or missing). */
	@:hlNative("haxeon_runtime", "__store_map")
	public static extern function map(path:String):Null<Bytes>;

	/** Total bytes currently held by active store memory mappings in this process. */
	@:hlNative("haxeon_runtime", "__store_mapped_bytes")
	public static extern function mappedBytes():Float;

	/** Takes the pages of every mapped store file out of resident memory now; a read of one brings it back. */
	@:hlNative("haxeon_runtime", "__store_evict_all")
	public static extern function evictMapped():Void;

	/** Releases the mapping behind `bytes` now; does nothing for bytes that are not mapped. */
	public static function unmap(bytes:Null<Bytes>):Void {
		if (bytes != null)
			nativeUnmap(bytes);
	}

	@:hlNative("haxeon_runtime", "__store_unmap")
	static extern function nativeUnmap(bytes:Bytes):Void;
}
