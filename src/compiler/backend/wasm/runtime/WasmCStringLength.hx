package compiler.backend.wasm.runtime;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes;

/**
 * `__haxeon_cstring_length(pointer)`: the bytes before the first NUL of a native string, shared by both Wasm backends.
 * It reads bytes up to a word boundary, then aligned words. An aligned word never crosses a page, so no read is past
 * the end of a memory that holds the terminator.
 */
class WasmCStringLength {
	static inline final NAME = "__haxeon_cstring_length";

	/** The function's index in `module`, adding it on the first request. */
	public static function findOrAdd(module:WasmModule):Int {
		for (index in 0...module.functions.length)
			if (module.functions[index].name == NAME)
				return module.imports.length + index;
		var pointer = 0, length = 1, word = 2;
		var address:Array<WasmInstruction> = [LocalGet(pointer), LocalGet(length), I32Add];
		var advance = (step:Int) -> [LocalGet(length), I32Const(step), I32Add, LocalSet(length)];
		// Leaves the function at the NUL; `aligned` leaves the loop first, to go on by words.
		var bytes = (aligned:Bool) -> {
			var loop:Array<WasmInstruction> = [Block(null), Loop(null)];
			if (aligned)
				loop = loop.concat(address).concat([I32Const(3), I32And, I32Eqz, BrIf(1)]);
			return loop.concat(address)
				.concat([I32Load8U(0), I32Eqz, If(null), LocalGet(length), Return, End])
				.concat(advance(1))
				.concat([Br(0), End, End]);
		};
		var words:Array<WasmInstruction> = [Block(null), Loop(null)];
		words = words.concat(address).concat([
			I32Load(0),
			LocalTee(word),
			I32Const(0x01010101),
			I32Sub,
			LocalGet(word),
			I32Const(-1),
			I32Xor,
			I32And,
			I32Const(0x80808080),
			I32And,
			BrIf(1)
		]).concat(advance(4)).concat([
			Br(0),
			End,
			End
		]);
		return module.addFunction(new WasmFunction(NAME, {parameters: [I32], results: [I32]},
			[{type: I32}, {type: I32}],
			bytes(true).concat(words).concat(bytes(false)).concat([Unreachable])));
	}
}
