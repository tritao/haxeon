package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.runtime.WasmNumberBoxes;
import compiler.backend.wasm.runtime.WasmUtf16Strings;

/**
 * Shared backend-agnostic string instruction builders for Wasm32 (`linear/WasmLinearStrings.hx`) and Wasm GC
 * (`gc/WasmGcStrings.hx`).
 */
class WasmStringSupport {
	/**
	 * Computes and stores the UTF-16 code-unit count of the string in `target`. When `asciiSource` is provided and is
	 * ASCII (`units == byteLength`), copies `target`'s byte length directly instead of scanning UTF-8 bytes.
	 */
	public static function countUnits(target:Int, loadLength:(Int) -> Array<WasmInstruction>,
			loadUnits:(Int) -> Array<WasmInstruction>, byteAt:(Int, Int) -> Array<WasmInstruction>,
			storeUnits:(Int, Int) -> Array<WasmInstruction>, allocate:() -> Int,
			?asciiSource:Int, ?asciiWordAt:(Int, Int) -> Array<WasmInstruction>):Array<WasmInstruction> {
		var units = allocate(),
			body = WasmUtf16Strings.count(loadLength(target), index -> byteAt(target, index), allocate, units,
				asciiWordAt == null ? null : index -> asciiWordAt(target, index));
		if (asciiSource != null)
			body = loadUnits(asciiSource)
				.concat(loadLength(asciiSource))
				.concat([I32Eq, If(null)])
				.concat(loadLength(target))
				.concat([LocalSet(units), Else])
				.concat(body)
				.concat([End]);
		return body.concat(storeUnits(target, units));
	}

	/**
	 * Reads a string byte at `offsetLocal`, yielding `-1` outside `[0, length)`. When `outputLocal` is null, returns
	 * directly; otherwise stores the result into `outputLocal`.
	 */
	public static function emitStringByteAt(offsetLocal:Int, loadLength:Array<WasmInstruction>,
			loadByte:Array<WasmInstruction>, ?outputLocal:Int):Array<WasmInstruction> {
		var outOfBounds:Array<WasmInstruction> = [LocalGet(offsetLocal), I32Const(0), I32LtS]
			.concat(loadLength)
			.concat([LocalGet(offsetLocal), I32LeS, I32Or]);
		return if (outputLocal == null)
			outOfBounds.concat([If(null), I32Const(-1), Return, End]).concat(loadByte).concat([Return]);
		else
			outOfBounds.concat([If(null), I32Const(-1), LocalSet(outputLocal), Else])
				.concat(loadByte)
				.concat([LocalSet(outputLocal), End]);
	}

	/**
	 * Compares two nullable strings in `left` and `right` for byte-for-byte equality, storing `0` or `1` in `output`.
	 * Null is equal only to null (distinct from the empty string).
	 */
	public static function emitStringEqual(left:Int, right:Int, leftLength:Int, rightLength:Int, index:Int,
			output:Int, isNull:(Int) -> Array<WasmInstruction>, loadLength:(Int) -> Array<WasmInstruction>,
			byteAt:(Int, Int) -> Array<WasmInstruction>):Array<WasmInstruction>
		return isNull(left)
			.concat(isNull(right))
			.concat([I32Or, If(null)])
			.concat(isNull(left))
			.concat(isNull(right))
			.concat([I32And, LocalSet(output), Else])
			.concat(loadLength(left))
			.concat([LocalSet(leftLength)])
			.concat(loadLength(right))
			.concat([
				LocalSet(rightLength),
				I32Const(0),
				LocalSet(output),
				LocalGet(leftLength),
				LocalGet(rightLength),
				I32Eq,
				If(null),
				I32Const(1),
				LocalSet(output),
				I32Const(0),
				LocalSet(index),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(leftLength),
				I32LtS,
				I32Eqz,
				BrIf(1)
			])
			.concat(byteAt(left, index))
			.concat(byteAt(right, index))
			.concat([
				I32Eq,
				I32Eqz,
				If(null),
				I32Const(0),
				LocalSet(output),
				Br(2),
				End,
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalSet(index),
				Br(0),
				End,
				End,
				End,
				End
			]);

	/**
	 * Dispatches a decoded `WasmNumberBoxes` value (`kindLocal`, `integerLocal`, `numberLocal`) to the float, int64,
	 * or uint64 string formatter. When `outputLocal` is null, returns the formatted string directly.
	 */
	public static function emitNumberBoxString(kindLocal:Int, integerLocal:Int, numberLocal:Int,
			floatFormatter:Null<Int>, int64Formatter:Null<Int>, uint64Formatter:Null<Int>,
			?outputLocal:Int):Array<WasmInstruction> {
		function finish(fn:Null<Int>, valueLocal:Int, trapIfMissing:Bool):Array<WasmInstruction> {
			if (fn == null)
				return trapIfMissing ? [Unreachable] : [];
			final out = outputLocal;
			return [LocalGet(valueLocal), Call(fn), out == null ? Return : LocalSet(out)];
		}
		var body:Array<WasmInstruction> = [
			LocalGet(kindLocal),
			If(null),
			LocalGet(kindLocal),
			I32Const(WasmNumberBoxes.FLOAT),
			I32Eq,
			If(null)
		].concat(finish(floatFormatter, numberLocal, true)).concat([End]);
		if (uint64Formatter != null || outputLocal == null)
			body = body.concat([
				LocalGet(kindLocal),
				I32Const(WasmNumberBoxes.UNSIGNED),
				I32Eq,
				If(null)
			]).concat(finish(uint64Formatter, integerLocal, outputLocal == null)).concat([End]);
		if (int64Formatter != null || outputLocal == null)
			body = body.concat([
				LocalGet(kindLocal),
				I32Const(WasmNumberBoxes.INTEGER),
				I32Eq,
				If(null)
			]).concat(finish(int64Formatter, integerLocal, outputLocal == null)).concat([End]);
		body.push(End);
		return body;
	}
}
