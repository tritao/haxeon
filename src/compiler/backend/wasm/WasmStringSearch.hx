package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmInstruction;

/**
 * The two strings of a search, as locals holding where each one's bytes start and how many there are (0 for a null
 * string), and the byte at the position a local holds. `local` allocates an i32 local.
 */
typedef WasmStringScan = {
	final textStart:Int;
	final textLength:Int;
	final needleStart:Int;
	final needleLength:Int;
	final textByte:Int->Array<WasmInstruction>;
	final needleByte:Int->Array<WasmInstruction>;
	final local:Void->Int;
}

/**
 * The bodies of `__string_byte_find`, `__string_byte_find_last` and `__string_byte_matches_at` on both Wasm backends,
 * answering as `native/runtime/strings.c` does. Each checks its bounds once, before it reads, and calls nothing, so it
 * allocates nothing.
 */
class WasmStringSearch {
	/** Whether `symbol` is one of `std.text.Storage`'s byte-search primitives. */
	public static function isSearch(symbol:String):Bool
		return switch symbol {
			case "__string_byte_find" | "__string_byte_find_last" | "__string_byte_matches_at": true;
			default: false;
		};

	/** Number of extra `i32` offset/length arguments taken after `(text, needle)` for search `symbol`. */
	public static inline function offsetCount(symbol:String):Int
		return symbol == "__string_byte_matches_at" ? 2 : 1;

	/** Emits the search body for `symbol` over `scan` with extra arguments starting at local 2. */
	public static function emit(symbol:String, scan:WasmStringScan):Array<WasmInstruction>
		return switch symbol {
			case "__string_byte_find": find(scan, 2);
			case "__string_byte_find_last": findLast(scan, 2);
			default: matchesAt(scan, 2, 3);
		};

	/** Returns where the needle first starts at the offset in `from` or after it, or -1. */
	public static function find(scan:WasmStringScan, from:Int):Array<WasmInstruction> {
		var at = scan.local(), last = scan.local(), first = scan.local();
		var body:Array<WasmInstruction> = [
			LocalGet(from),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(from),
			End,
			LocalGet(scan.textLength),
			LocalGet(scan.needleLength),
			I32Sub,
			LocalGet(from),
			I32LtS,
			If(null),
			I32Const(-1),
			Return,
			End,
			LocalGet(scan.needleLength),
			I32Eqz,
			If(null),
			LocalGet(from),
			Return,
			End,
			LocalGet(scan.textStart),
			LocalGet(from),
			I32Add,
			LocalSet(at),
			LocalGet(scan.textStart),
			LocalGet(scan.textLength),
			I32Add,
			LocalGet(scan.needleLength),
			I32Sub,
			LocalSet(last)
		];
		return body.concat(scan.needleByte(scan.needleStart))
			.concat([LocalSet(first), Block(null), Loop(null)])
			.concat(returnIfMatchAt(scan, at, first))
			.concat([
				LocalGet(at),
				LocalGet(last),
				I32Eq,
				BrIf(1),
				LocalGet(at),
				I32Const(1),
				I32Add,
				LocalSet(at),
				Br(0),
				End,
				End,
				I32Const(-1),
				Return
			]);
	}

	/** Returns where the last needle that ends at the offset in `before` or earlier starts, or -1. */
	public static function findLast(scan:WasmStringScan, before:Int):Array<WasmInstruction> {
		var at = scan.local(), first = scan.local();
		var body:Array<WasmInstruction> = [
			LocalGet(scan.textLength),
			LocalGet(before),
			I32LtS,
			If(null),
			LocalGet(scan.textLength),
			LocalSet(before),
			End,
			LocalGet(before),
			LocalGet(scan.needleLength),
			I32LtS,
			If(null),
			I32Const(-1),
			Return,
			End,
			LocalGet(scan.needleLength),
			I32Eqz,
			If(null),
			LocalGet(before),
			Return,
			End,
			LocalGet(scan.textStart),
			LocalGet(before),
			I32Add,
			LocalGet(scan.needleLength),
			I32Sub,
			LocalSet(at)
		];
		return body.concat(scan.needleByte(scan.needleStart))
			.concat([LocalSet(first), Block(null), Loop(null)])
			.concat(returnIfMatchAt(scan, at, first))
			.concat([
				LocalGet(at),
				LocalGet(scan.textStart),
				I32Eq,
				BrIf(1),
				LocalGet(at),
				I32Const(1),
				I32Sub,
				LocalSet(at),
				Br(0),
				End,
				End,
				I32Const(-1),
				Return
			]);
	}

	/** Returns whether the first `length` bytes of the needle are at byte `at` of the text. */
	public static function matchesAt(scan:WasmStringScan, at:Int, length:Int):Array<WasmInstruction> {
		var textAt = scan.local(), needleAt = scan.local(), needleEnd = scan.local();
		var body:Array<WasmInstruction> = [
			LocalGet(length),
			I32Const(0),
			I32LeS,
			If(null),
			I32Const(1),
			Return,
			End,
			LocalGet(at),
			I32Const(0),
			I32LtS,
			LocalGet(scan.needleLength),
			LocalGet(length),
			I32LtS,
			I32Or,
			LocalGet(scan.textLength),
			LocalGet(length),
			I32Sub,
			LocalGet(at),
			I32LtS,
			I32Or,
			If(null),
			I32Const(0),
			Return,
			End,
			LocalGet(scan.textStart),
			LocalGet(at),
			I32Add,
			LocalSet(textAt),
			LocalGet(scan.needleStart),
			LocalSet(needleAt),
			LocalGet(scan.needleStart),
			LocalGet(length),
			I32Add,
			LocalSet(needleEnd),
			Loop(null)
		];
		return body.concat(scan.textByte(textAt))
			.concat(scan.needleByte(needleAt))
			.concat([
				I32Eq,
				I32Eqz,
				If(null),
				I32Const(0),
				Return,
				End
			])
			.concat(advance(textAt))
			.concat(advance(needleAt))
			.concat([
				LocalGet(needleAt),
				LocalGet(needleEnd),
				I32Eq,
				I32Eqz,
				BrIf(0),
				End,
				I32Const(1),
				Return
			]);
	}

	/**
	 * Returns the offset of position `at` if the needle, which is not empty and has room there, is at it. The bytes after
	 * the first, `first`, are compared only where that one is.
	 */
	static function returnIfMatchAt(scan:WasmStringScan, at:Int, first:Int):Array<WasmInstruction> {
		var textAt = scan.local(), needleAt = scan.local(), needleEnd = scan.local();
		return scan.textByte(at)
			.concat([
				LocalGet(first),
				I32Eq,
				If(null),
				LocalGet(at),
				I32Const(1),
				I32Add,
				LocalSet(textAt),
				LocalGet(scan.needleStart),
				I32Const(1),
				I32Add,
				LocalSet(needleAt),
				LocalGet(scan.needleStart),
				LocalGet(scan.needleLength),
				I32Add,
				LocalSet(needleEnd),
				Block(null),
				Loop(null),
				LocalGet(needleAt),
				LocalGet(needleEnd),
				I32Eq,
				If(null),
				LocalGet(at),
				LocalGet(scan.textStart),
				I32Sub,
				Return,
				End
			])
			.concat(scan.textByte(textAt))
			.concat(scan.needleByte(needleAt))
			.concat([I32Eq, I32Eqz, BrIf(1)])
			.concat(advance(textAt))
			.concat(advance(needleAt))
			.concat([Br(0), End, End, End]);
	}

	static function advance(position:Int):Array<WasmInstruction>
		return [LocalGet(position), I32Const(1), I32Add, LocalSet(position)];
}
