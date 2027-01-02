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

	/**
	 * `size` bytes to write and read, in a mapped file of their own in `directory` that has no name, or null where there can be none:
	 * the system may write their pages out and take them back, and the mapping goes once nothing holds the bytes or a view of them.
	 */
	@:hlNative("haxeon_runtime", "__store_scratch")
	public static extern function scratch(directory:String, size:Int):Null<Bytes>;

	/**
	 * Moves what `bytes` holds to `target` from `offset`, where all its holders then read it, and lets go of its own block. False,
	 * moving nothing, when it is empty or over memory it does not own. The caller vouches that no view of `bytes` is kept.
	 */
	@:hlNative("haxeon_runtime", "__store_move")
	public static extern function move(bytes:Bytes, target:Bytes, offset:Int):Bool;

	/** The bytes of `text`'s storage, without the NUL after them. */
	@:hlNative("haxeon_runtime", "__store_text_size")
	public static extern function textSize(text:String):Int;

	/** Whether `text`'s storage lies in a mapped file. */
	@:hlNative("haxeon_runtime", "__store_holds_text")
	public static extern function holdsText(text:String):Bool;

	/**
	 * Moves the storage of `text` and the NUL after it to `target` from `offset`, for all that hold the String, and for those of
	 * `over`, the Bytes made over it (`Bytes.overString`), if any. Nothing keeps
	 * `target` for it: the caller holds it for as long as any may.
	 */
	@:hlNative("haxeon_runtime", "__store_move_text")
	public static extern function moveText(text:String, over:Null<Bytes>, target:Bytes, offset:Int):Void;

	/** Whether `at` lies in a mapped file. */
	public static inline function holds<T>(at:runtime.memory.RawPtr<T>):Bool
		return unsafe {
			nativeHolds(at.castTo())
		};

	@:hlNative("haxeon_runtime", "__store_holds")
	static extern function nativeHolds(at:runtime.memory.RawPtr<UInt8>):Bool;

	/** What a `runtime.memory.Span` over memory of `bytes` holds as its owner, to keep that memory. */
	public static inline function owner(bytes:Bytes):runtime.memory.RawPtr<Dynamic>
		return unsafe {
			nativeOwner(bytes).castTo()
		};

	@:hlNative("haxeon_runtime", "__store_owner")
	static extern function nativeOwner(bytes:Bytes):runtime.memory.RawPtr<UInt8>;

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
