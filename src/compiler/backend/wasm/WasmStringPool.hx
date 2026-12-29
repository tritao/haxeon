package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import haxe.io.Bytes;

typedef WasmPackedStringPool = {
	final bytes:Bytes;
	final offsets:Bytes;
	final narrow:Bool;
	final count:Int;
	final allAscii:Bool;
}

/**
 * Deduplicated UTF-8 string-literal pool shared by Wasm GC and Wasm32: packs all literal UTF-8 bytes into one
 * contiguous blob plus a compact `(count + 1)` u16/u32 offset table.
 */
class WasmStringPool {
	final ids:Map<String, Int> = [];
	final entries:Array<{bytes:Bytes, offset:Int}> = [];
	public var totalBytes(default, null):Int = 0;
	public var allAscii(default, null):Bool = true;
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
			if (allAscii)
				for (index in 0...utf8.length)
					if (utf8.get(index) >= 0x80) {
						allAscii = false;
						break;
					}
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
			count: count,
			allAscii: allAscii
		};
	}

	/**
	 * Counts UTF-16 code units in a UTF-8 byte sequence of length `lengthLocal`, storing the result in `utf16Local`.
	 * `readByteAtCursor` must push the unsigned byte at `cursorLocal` (0..255) onto the Wasm value stack.
	 */
	public static function utf16LengthLoop(lengthLocal:Int, cursorLocal:Int, utf16Local:Int, byteLocal:Int,
			readByteAtCursor:Array<WasmInstruction>):Array<WasmInstruction> {
		var out:Array<WasmInstruction> = [
			I32Const(0),
			LocalSet(cursorLocal),
			I32Const(0),
			LocalSet(utf16Local),
			Block(null),
			Loop(null),
			LocalGet(lengthLocal),
			LocalGet(cursorLocal),
			I32LeU,
			BrIf(1)
		];
		for (instruction in readByteAtCursor)
			out.push(instruction);
		for (instruction in [
			LocalTee(byteLocal),
			I32Const(0xC0),
			I32And,
			I32Const(0x80),
			I32Eq,
			I32Eqz,
			If(null),
			LocalGet(utf16Local),
			I32Const(1),
			I32Const(0xF0),
			LocalGet(byteLocal),
			I32LeU,
			I32Add,
			I32Add,
			LocalSet(utf16Local),
			End,
			LocalGet(cursorLocal),
			I32Const(1),
			I32Add,
			LocalSet(cursorLocal),
			Br(0),
			End,
			End
		])
			out.push(instruction);
		return out;
	}
}
