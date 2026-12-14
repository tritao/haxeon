package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmTypes.WasmInstruction;

/**
 * One string as generated code reaches it: its UTF-8 bytes, and the count of its UTF-16 units, which every string holds
 * from its creation, so an ASCII string, whose count is its byte length, is indexed directly.
 */
typedef Utf8String = {
	/** Pushes the byte length. */
	final byteLength:Array<WasmInstruction>;

	/** Pushes the byte at the offset in a local. */
	final byteAt:Int->Array<WasmInstruction>;

	/** Pushes the count of UTF-16 units. */
	final units:Array<WasmInstruction>;
}

/** UTF-16 coordinates over the UTF-8 storage shared by the Wasm string ABIs. */
@:nullSafety(Strict)
class WasmUtf16Strings {
	/** The string's length in UTF-16 units, which it holds. */
	public static function length(text:Utf8String, allocate:Void->Int, destination:Int):Array<WasmInstruction>
		return text.units.concat([LocalSet(destination)]);

	/** Whether the string is ASCII, its UTF-16 units then being its bytes, as 1 or 0. */
	public static function ascii(text:Utf8String, allocate:Void->Int, destination:Int):Array<WasmInstruction>
		return length(text, allocate, destination).concat([LocalGet(destination)]).concat(text.byteLength).concat([
			I32Eq,
			LocalSet(destination)
		]);

	/** Counts the UTF-16 units of UTF-8 bytes, for a string made from bytes whose count nothing gives. */
	public static function count(byteLength:Array<WasmInstruction>, byteAt:Int->Array<WasmInstruction>,
			allocate:Void->Int, destination:Int):Array<WasmInstruction> {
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

	/**
	 * Finds a UTF-8 boundary; half marks the low-surrogate position within a scalar. `ascii` is a local holding whether
	 * the string is ASCII, where the unit index is the byte offset.
	 */
	public static function byteOffset(text:Utf8String, allocate:Void->Int, ascii:Int, index:Int, destination:Int,
			half:Int):Array<WasmInstruction> {
		var byteLength = text.byteLength,
			byteAt = text.byteAt,
			size = allocate(),
			offset = allocate(),
			units = allocate(),
			lead = allocate(),
			width = allocate();
		var direct = byteLength.concat([
			LocalSet(size),
			I32Const(0),
			LocalSet(half),
			LocalGet(index),
			LocalSet(destination),
			LocalGet(destination),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(destination),
			End,
			LocalGet(size),
			LocalGet(destination),
			I32LtS,
			If(null),
			LocalGet(size),
			LocalSet(destination),
			End
		]);
		var body = byteLength.concat([
			LocalSet(size),
			I32Const(0),
			LocalSet(offset),
			I32Const(0),
			LocalSet(units),
			I32Const(0),
			LocalSet(half),
			Block(null),
			Loop(null),
			LocalGet(units),
			LocalGet(index),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(offset),
			LocalGet(size),
			I32LtS,
			I32Eqz,
			BrIf(1)
		]);
		body = body.concat(byteAt(offset)).concat([
			LocalSet(lead),
			I32Const(1),
			LocalSet(width),
			LocalGet(lead),
			I32Const(0x80),
			I32LtS,
			I32Eqz,
			If(null),
			LocalGet(lead),
			I32Const(0xe0),
			I32LtS,
			If(null),
			I32Const(2),
			LocalSet(width),
			Else,
			LocalGet(lead),
			I32Const(0xf0),
			I32LtS,
			If(null),
			I32Const(3),
			LocalSet(width),
			Else,
			LocalGet(units),
			I32Const(1),
			I32Add,
			LocalGet(index),
			I32Eq,
			If(null),
			I32Const(1),
			LocalSet(half),
			Br(5),
			End,
			I32Const(4),
			LocalSet(width),
			LocalGet(units),
			I32Const(1),
			I32Add,
			LocalSet(units),
			End,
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
			End,
			LocalGet(offset),
			LocalSet(destination)
		]);
		return [LocalGet(ascii), If(null)].concat(direct).concat([Else]).concat(body).concat([End]);
	}

	/** Copies complete UTF-8 scalars and encodes any selected surrogate half as WTF-8. */
	public static function substring(text:Utf8String, allocateLocal:Void->Int, startArgument:Int,
			endArgument:Int, allocateBuffer:Int->Array<WasmInstruction>,
			copyBytes:(Int, Int, Int) -> Array<WasmInstruction>,
			storeByte:(Int, Int) -> Array<WasmInstruction>,
			finish:(Int, Int) -> Array<WasmInstruction>):Array<WasmInstruction> {
		var size = allocateLocal(),
			start = allocateLocal(),
			end = allocateLocal(),
			first = allocateLocal(),
			last = allocateLocal(),
			firstHalf = allocateLocal(),
			lastHalf = allocateLocal(),
			copied = allocateLocal(),
			total = allocateLocal(),
			prefix = allocateLocal(),
			suffix = allocateLocal(),
			offset = allocateLocal(),
			code = allocateLocal(),
			byte = allocateLocal(),
			isAscii = allocateLocal();
		var body = ascii(text, allocateLocal, isAscii).concat(length(text, allocateLocal, size)).concat([
			LocalGet(startArgument),
			LocalSet(start),
			LocalGet(endArgument),
			LocalSet(end),
			// Clamp both indexes into the string, then swap a reversed pair, as Haxe's substring does.
			LocalGet(start),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(start),
			End,
			LocalGet(size),
			LocalGet(start),
			I32LtS,
			If(null),
			LocalGet(size),
			LocalSet(start),
			End,
			LocalGet(end),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(end),
			End,
			LocalGet(size),
			LocalGet(end),
			I32LtS,
			If(null),
			LocalGet(size),
			LocalSet(end),
			End,
			LocalGet(end),
			LocalGet(start),
			I32LtS,
			If(null),
			LocalGet(start),
			LocalSet(total),
			LocalGet(end),
			LocalSet(start),
			LocalGet(total),
			LocalSet(end),
			End
		]);
		body = body.concat(byteOffset(text, allocateLocal, isAscii, start, first, firstHalf));
		body = body.concat(byteOffset(text, allocateLocal, isAscii, end, last, lastHalf));
		body = body.concat([
			LocalGet(start),
			LocalGet(end),
			I32Eq,
			If(null),
			I32Const(0),
			LocalSet(firstHalf),
			I32Const(0),
			LocalSet(lastHalf),
			Else,
			LocalGet(firstHalf),
			If(null),
			LocalGet(first),
			I32Const(4),
			I32Add,
			LocalSet(first),
			End,
			End,
			LocalGet(last),
			LocalGet(first),
			I32Sub,
			LocalSet(copied),
			LocalGet(firstHalf),
			I32Const(3),
			I32Mul,
			LocalSet(prefix),
			LocalGet(lastHalf),
			I32Const(3),
			I32Mul,
			LocalSet(suffix),
			LocalGet(copied),
			LocalGet(prefix),
			I32Add,
			LocalGet(suffix),
			I32Add,
			LocalSet(total)
		]);
		body = body.concat(allocateBuffer(total));
		body = body.concat(copyBytes(first, prefix, copied));
		body = body.concat([LocalGet(firstHalf), If(null)]);
		body = body.concat(charCodeAt(text, allocateLocal, start, code));
		body = body.concat([I32Const(0), LocalSet(offset)]);
		body = body.concat(writeSurrogate(code, offset, byte, storeByte)).concat([
			End,
			LocalGet(lastHalf),
			If(null),
			LocalGet(end),
			I32Const(1),
			I32Sub,
			LocalSet(offset)
		]);
		body = body.concat(charCodeAt(text, allocateLocal, offset, code));
		body = body.concat([LocalGet(prefix), LocalGet(copied), I32Add, LocalSet(offset)]);
		body = body.concat(writeSurrogate(code, offset, byte, storeByte)).concat([End]);
		// The clamped indexes are units, so the substring's count is their difference.
		var units = allocateLocal();
		return body.concat([LocalGet(end), LocalGet(start), I32Sub, LocalSet(units)]).concat(finish(total, units));
	}

	static function writeSurrogate(code:Int, offset:Int, byte:Int,
			storeByte:(Int, Int) -> Array<WasmInstruction>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [];
		for (shift in [12, 6, 0]) {
			body = body.concat([
				LocalGet(code),
				I32Const(shift),
				I32ShrU,
				I32Const(shift == 12 ? 15 : 63),
				I32And,
				I32Const(shift == 12 ? 0xe0 : 0x80),
				I32Or,
				LocalSet(byte)
			]);
			body = body.concat(storeByte(offset, byte));
			body = body.concat([LocalGet(offset), I32Const(1), I32Add, LocalSet(offset)]);
		}
		return body;
	}

	/** Search in UTF-16 units, streaming the UTF-8 storage without allocating converted strings. */
	public static function indexOf(value:Utf8String, needle:Utf8String, allocate:Void->Int, startArgument:Null<Int>,
			reverse:Bool, destination:Int):Array<WasmInstruction> {
		var valueAt = value.byteAt,
			needleAt = needle.byteAt,
			valueAscii = allocate(),
			size = allocate(),
			needleSize = allocate(),
			start = allocate(),
			limit = allocate(),
			candidate = allocate(),
			offset = allocate(),
			half = allocate(),
			leftOffset = allocate(),
			leftHalf = allocate(),
			rightOffset = allocate(),
			rightHalf = allocate(),
			inner = allocate(),
			left = allocate(),
			right = allocate();
		var body = ascii(value, allocate, valueAscii).concat(length(value, allocate, size))
			.concat(length(needle, allocate, needleSize));
		body = body.concat([I32Const(-1), LocalSet(destination)]);
		body = body.concat(startArgument == null
			? (reverse ? [LocalGet(size)] : [I32Const(0)]) : [LocalGet(startArgument)]);
		body = body.concat([LocalSet(start), Block(null), LocalGet(start), I32Const(0), I32LtS]);
		if (reverse)
			body = body.concat([BrIf(0)]);
		else
			body = body.concat([If(null), I32Const(0), LocalSet(start), End]);
		body = body.concat([LocalGet(start), LocalGet(size), I32LeS, I32Eqz, If(null)]);
		if (reverse)
			body = body.concat([LocalGet(size), LocalSet(start)]);
		else
			body = body.concat([Br(1)]);
		body = body.concat([
			End,
			LocalGet(needleSize),
			I32Eqz,
			If(null),
			LocalGet(start),
			LocalSet(destination),
			Br(1),
			End,
			LocalGet(size),
			LocalGet(needleSize),
			I32Sub,
			LocalSet(limit)
		]);
		if (reverse)
			body = body.concat([
				LocalGet(start),
				LocalGet(limit),
				I32LtS,
				If(null),
				LocalGet(start),
				LocalSet(limit),
				End,
				I32Const(0)
			]);
		else
			body.push(LocalGet(start));
		body = body.concat([LocalSet(candidate)]);
		body = body.concat(byteOffset(value, allocate, valueAscii, candidate, offset, half));
		body = body.concat([
			Loop(null),
			LocalGet(candidate),
			LocalGet(limit),
			I32LeS,
			I32Eqz,
			BrIf(1),
			LocalGet(offset),
			LocalSet(leftOffset),
			LocalGet(half),
			LocalSet(leftHalf),
			I32Const(0),
			LocalSet(rightOffset),
			I32Const(0),
			LocalSet(rightHalf),
			I32Const(0),
			LocalSet(inner),
			Block(null),
			Loop(null),
			LocalGet(inner),
			LocalGet(needleSize),
			I32Eq,
			BrIf(1)
		]);
		body = body.concat(readUnit(valueAt, allocate, leftOffset, leftHalf, left));
		body = body.concat(readUnit(needleAt, allocate, rightOffset, rightHalf, right));
		body = body.concat([
			LocalGet(left),
			LocalGet(right),
			I32Eq,
			I32Eqz,
			BrIf(1),
			LocalGet(inner),
			I32Const(1),
			I32Add,
			LocalSet(inner),
			Br(0),
			End,
			End,
			LocalGet(inner),
			LocalGet(needleSize),
			I32Eq,
			If(null),
			LocalGet(candidate),
			LocalSet(destination)
		]);
		if (!reverse)
			body.push(Br(2));
		body.push(End);
		body = body.concat(readUnit(valueAt, allocate, offset, half, left));
		return body.concat([LocalGet(candidate), I32Const(1), I32Add, LocalSet(candidate), Br(0), End, End]);
	}

	/** Consume one UTF-16 code unit; the low surrogate shares its scalar's byte offset. */
	static function readUnit(byteAt:Int->Array<WasmInstruction>, allocate:Void->Int, offset:Int, half:Int,
			destination:Int):Array<WasmInstruction> {
		var scalar = allocate(),
			width = allocate(),
			next = allocate(),
			index = allocate();
		var body = byteAt(offset).concat([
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
			I32Const(31),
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
			I32Const(15),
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
			BrIf(1),
			LocalGet(offset),
			LocalGet(next),
			I32Add,
			LocalSet(index),
			LocalGet(scalar),
			I32Const(6),
			I32Shl
		]);
		body = body.concat(byteAt(index)).concat([
			I32Const(63),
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
			LocalGet(scalar),
			I32Const(0xffff),
			I32LeS,
			I32Eqz,
			If(null),
			LocalGet(half),
			I32Eqz,
			If(null),
			LocalGet(scalar),
			I32Const(0x10000),
			I32Sub,
			I32Const(10),
			I32ShrU,
			I32Const(0xd800),
			I32Add,
			LocalSet(destination),
			I32Const(1),
			LocalSet(half),
			Else,
			LocalGet(scalar),
			I32Const(0x10000),
			I32Sub,
			I32Const(1023),
			I32And,
			I32Const(0xdc00),
			I32Add,
			LocalSet(destination),
			I32Const(0),
			LocalSet(half),
			LocalGet(offset),
			LocalGet(width),
			I32Add,
			LocalSet(offset),
			End,
			Else,
			LocalGet(scalar),
			LocalSet(destination),
			LocalGet(offset),
			LocalGet(width),
			I32Add,
			LocalSet(offset),
			End
		]);
		return body;
	}

	/** The UTF-16 unit at `index`, or `-1` outside the string: an ASCII string's byte there, read directly. */
	public static function charCodeAt(text:Utf8String, allocate:Void->Int, index:Int,
			destination:Int):Array<WasmInstruction> {
		var byteLength = text.byteLength,
			byteAt = text.byteAt,
			isAscii = allocate(),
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
		// Outside the string, the scan below leaves `destination` at -1.
		return ascii(text, allocate, isAscii).concat([
			LocalGet(isAscii),
			LocalGet(index),
			I32Const(0),
			I32LtS,
			I32Eqz,
			I32And,
			LocalGet(index)
		]).concat(byteLength).concat([
			I32LtS,
			I32And,
			If(null)
		]).concat(byteAt(index)).concat([
			LocalSet(destination),
			Else
		]).concat(body).concat([End]);
	}
}
