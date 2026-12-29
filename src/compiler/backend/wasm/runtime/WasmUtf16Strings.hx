package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmTypes.WasmInstruction;

/** One string as generated code reaches it: its UTF-8 bytes. */
typedef Utf8String = {
	/** Pushes the byte length. */
	final byteLength:Array<WasmInstruction>;

	/** Pushes the byte at the offset in a local. */
	final byteAt:(Int) -> Array<WasmInstruction>;

	/** Pushes whether the eight bytes at the offset in a local are all ASCII, where they can be read at once. */
	final ?asciiWordAt:(Int) -> Array<WasmInstruction>;
}

/**
 * UTF-16 coordinates over the UTF-8 storage shared by the Wasm string ABIs, for Haxe's integer String API. No string
 * holds its count of UTF-16 units: each call reads the bytes (ADR 0012).
 */
class WasmUtf16Strings {
	/** The string's length in UTF-16 units, counted from its bytes. */
	public static function length(text:Utf8String, allocate:() -> Int, destination:Int):Array<WasmInstruction>
		return count(text.byteLength, text.byteAt, allocate, destination, text.asciiWordAt);

	/**
	 * Counts the UTF-16 units of UTF-8 bytes: one for each byte
	 * that starts a character, and one more for a character past the basic plane (a surrogate pair).
	 * `asciiWordAt`, when the bytes can be read eight at a time, is nonzero if the eight at an offset are all ASCII;
	 * it is asked at every eighth offset.
	 */
	static function count(byteLength:Array<WasmInstruction>, byteAt:(Int) -> Array<WasmInstruction>,
			allocate:() -> Int, destination:Int,
			?asciiWordAt:(Int) -> Array<WasmInstruction>):Array<WasmInstruction> {
		var size = allocate(),
			offset = allocate(),
			count = allocate(),
			lead = allocate();
		var body = byteLength.concat([
			LocalSet(size),
			I32Const(0),
			LocalSet(offset),
			I32Const(0),
			LocalSet(count),
			Block(null),
			Loop(null),
			LocalGet(offset),
			LocalGet(size),
			I32LtS,
			I32Eqz,
			BrIf(1)
		]);
		if (asciiWordAt != null) {
			body = body.concat([
				LocalGet(offset),
				I32Const(7),
				I32And,
				I32Eqz,
				LocalGet(offset),
				LocalGet(size),
				I32Const(8),
				I32Sub,
				I32LeS,
				I32And,
				If(null)
			]);
			// Nested so that no byte past the length is read.
			body = body.concat(asciiWordAt(offset)).concat([
				If(null),
				LocalGet(count),
				I32Const(8),
				I32Add,
				LocalSet(count),
				LocalGet(offset),
				I32Const(8),
				I32Add,
				LocalSet(offset),
				Br(2),
				End,
				End
			]);
		}
		body = body.concat(byteAt(offset)).concat([
			LocalSet(lead),
			LocalGet(lead),
			I32Const(0xc0),
			I32And,
			I32Const(0x80),
			I32Eq,
			I32Eqz,
			If(null),
			LocalGet(count),
			I32Const(1),
			I32Add,
			LocalSet(count),
			LocalGet(lead),
			I32Const(0xf0),
			I32LtS,
			I32Eqz,
			If(null),
			LocalGet(count),
			I32Const(1),
			I32Add,
			LocalSet(count),
			End,
			End,
			LocalGet(offset),
			I32Const(1),
			I32Add,
			LocalSet(offset),
			Br(0),
			End,
			End,
			LocalGet(count),
			LocalSet(destination)
		]);
		return body;
	}

	/** The UTF-16 unit at `index`, or `-1` outside the string, found by reading the characters before it. */
	public static function charCodeAt(text:Utf8String, allocate:() -> Int, index:Int,
			destination:Int):Array<WasmInstruction> {
		var byteLength = text.byteLength,
			byteAt = text.byteAt,
			size = allocate(),
			offset = allocate(),
			units = allocate(),
			scalar = allocate(),
			width = allocate(),
			next = allocate();
		var body = byteLength.concat([
			LocalSet(size),
			I32Const(0),
			LocalSet(offset),
			I32Const(0),
			LocalSet(units),
			I32Const(-1),
			LocalSet(destination),
			Block(null),
			LocalGet(index),
			I32Const(0),
			I32LtS,
			BrIf(0),
			Loop(null),
			LocalGet(offset),
			LocalGet(size),
			I32LtS,
			I32Eqz,
			BrIf(1)
		]);
		body = body.concat(byteAt(offset)).concat([
			LocalSet(scalar),
			I32Const(1),
			LocalSet(width),
			LocalGet(scalar),
			I32Const(0x80),
			I32LtS,
			I32Eqz,
			If(null),
			LocalGet(scalar),
			I32Const(0xe0),
			I32LtS,
			If(null),
			I32Const(2),
			LocalSet(width),
			LocalGet(scalar),
			I32Const(0x1f),
			I32And,
			LocalSet(scalar),
			Else,
			LocalGet(scalar),
			I32Const(0xf0),
			I32LtS,
			If(null),
			I32Const(3),
			LocalSet(width),
			LocalGet(scalar),
			I32Const(0x0f),
			I32And,
			LocalSet(scalar),
			Else,
			I32Const(4),
			LocalSet(width),
			LocalGet(scalar),
			I32Const(7),
			I32And,
			LocalSet(scalar),
			End,
			End,
			I32Const(1),
			LocalSet(next),
			Block(null),
			Loop(null),
			LocalGet(next),
			LocalGet(width),
			I32LtS,
			I32Eqz,
			BrIf(1)
		]);
		var byteIndex = allocate();
		body = body.concat([
			LocalGet(offset),
			LocalGet(next),
			I32Add,
			LocalSet(byteIndex),
			LocalGet(scalar),
			I32Const(6),
			I32Shl
		]);
		body = body.concat(byteAt(byteIndex)).concat([
			I32Const(0x3f),
			I32And,
			I32Or,
			LocalSet(scalar),
			LocalGet(next),
			I32Const(1),
			I32Add,
			LocalSet(next),
			Br(0),
			End,
			End,
			End,
			LocalGet(units),
			LocalGet(index),
			I32Eq,
			If(null),
			LocalGet(scalar),
			I32Const(0xffff),
			I32LeS,
			I32Eqz,
			If(I32),
			LocalGet(scalar),
			I32Const(0x10000),
			I32Sub,
			I32Const(10),
			I32ShrU,
			I32Const(0xd800),
			I32Add,
			Else,
			LocalGet(scalar),
			End,
			LocalSet(destination),
			Br(2),
			End,
			LocalGet(scalar),
			I32Const(0xffff),
			I32LeS,
			I32Eqz,
			If(null),
			LocalGet(units),
			I32Const(1),
			I32Add,
			LocalSet(units),
			LocalGet(units),
			LocalGet(index),
			I32Eq,
			If(null),
			LocalGet(scalar),
			I32Const(0x10000),
			I32Sub,
			I32Const(0x3ff),
			I32And,
			I32Const(0xdc00),
			I32Add,
			LocalSet(destination),
			Br(3),
			End,
			End,
			LocalGet(units),
			I32Const(1),
			I32Add,
			LocalSet(units),
			LocalGet(offset),
			LocalGet(width),
			I32Add,
			LocalSet(offset),
			Br(0),
			End,
			Unreachable,
			End
		]);
		// Outside the string, the scan leaves `destination` at -1.
		return body;
	}
}
