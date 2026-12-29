package compiler.backend.wasm;

import std.bytes.Bytes;

typedef WasmPackedStringPool = {
	final bytes:Bytes;
	final offsets:Bytes;
	final narrow:Bool;
	final count:Int;
}

/**
 * Deduplicated UTF-8 string-literal pool shared by Wasm GC and Wasm32: packs all literal UTF-8 bytes into one
 * contiguous blob plus a compact `(count + 1)` u16/u32 offset table.
 */
class WasmStringPool {
	final ids:Map<String, Int> = [];
	final entries:Array<{bytes:Bytes, offset:Int}> = [];
	public var totalBytes(default, null):Int = 0;
	public var count(get, never):Int;

	public function new() {}

	inline function get_count():Int
		return entries.length;

	public function intern(value:String):Int {
		var id = ids.get(value);
		if (id == null) {
			var utf8 = Bytes.ofString(value);
			id = entries.length;
			ids.set(value, id);
			entries.push({bytes: utf8, offset: totalBytes});
			totalBytes += utf8.length;
		}
		return id;
	}

	public function idOf(value:String):Null<Int>
		return ids.get(value);

	public function entriesMap():Map<String, Int>
		return ids;

	/** Upper bound on linear-memory bytes needed if every pooled string is materialized as a NUL-terminated object. */
	public function linearMaterializedBytes(headerSize:Int, alignment:Int):Int {
		var total = 0;
		for (entry in entries)
			total += WasmModuleSupport.align(headerSize + entry.bytes.length + 1, alignment);
		return total;
	}

	public function pack():WasmPackedStringPool {
		var count = entries.length,
			bytesBlob = Bytes.alloc(totalBytes),
			narrow = totalBytes <= 0xFFFF,
			offsetsBlob = Bytes.alloc((count + 1) * (narrow ? 2 : 4));
		for (index in 0...count) {
			var entry = entries[index];
			if (entry.bytes.length > 0)
				bytesBlob.blit(entry.offset, entry.bytes, 0, entry.bytes.length);
			if (narrow)
				offsetsBlob.setUInt16(index * 2, entry.offset);
			else
				offsetsBlob.setInt32(index * 4, entry.offset);
		}
		if (narrow)
			offsetsBlob.setUInt16(count * 2, totalBytes);
		else
			offsetsBlob.setInt32(count * 4, totalBytes);
		return {
			bytes: bytesBlob,
			offsets: offsetsBlob,
			narrow: narrow,
			count: count
		};
	}
}
