package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes;
import compiler.core.InternalError;

/**
 * The copies between a GC byte array and linear memory. Wasm GC has no bulk instruction for them, so each direction is
 * one shared function that moves a 32-bit word per linear access, then the last bytes one at a time. Both take
 * `(storage, offset, pointer, length)`.
 */
class WasmGcBoundaryCopy {
	static inline final TO_LINEAR = "__haxeon_gc_copy_to_linear";
	static inline final FROM_LINEAR = "__haxeon_gc_copy_from_linear";

	static inline final STORAGE = 0;
	static inline final OFFSET = 1;
	static inline final POINTER = 2;
	static inline final LENGTH = 3;
	static inline final POSITION = 4;
	static inline final WORD = 5;

	/** Adds the directions the program uses; call before anything is lowered. */
	public static function register(gc:WasmGcContext, module:WasmModule, toLinear:Bool, fromLinear:Bool):Void {
		var type:WasmFunctionType = {
			parameters: [Ref({nullable: true, heap: Type(gc.plan.byteArrayTypeIndex)}), I32, I32, I32],
			results: []
		};
		var locals:Array<WasmLocal> = [{type: I32}, {type: I32}];
		if (toLinear)
			gc.functions.set(TO_LINEAR,
				module.addFunction(new WasmFunction(TO_LINEAR, type, locals,
				toLinearBody(gc.plan.byteArrayTypeIndex))));
		if (fromLinear)
			gc.functions.set(FROM_LINEAR,
				module.addFunction(new WasmFunction(FROM_LINEAR, type, locals,
				fromLinearBody(gc.plan.byteArrayTypeIndex))));
	}

	/** Copies `length` bytes of a GC array, from `offset`, to `pointer`. */
	public static function toLinear(gc:WasmGcContext, storage:Array<WasmInstruction>, offset:Array<WasmInstruction>,
			pointer:Array<WasmInstruction>, length:Array<WasmInstruction>):Array<WasmInstruction>
		return call(gc, TO_LINEAR, storage, offset, pointer, length);

	/** Copies `length` bytes at `pointer` into a GC array, from `offset`. */
	public static function fromLinear(gc:WasmGcContext, storage:Array<WasmInstruction>, offset:Array<WasmInstruction>,
			pointer:Array<WasmInstruction>, length:Array<WasmInstruction>):Array<WasmInstruction>
		return call(gc, FROM_LINEAR, storage, offset, pointer, length);

	static function call(gc:WasmGcContext, name:String, storage:Array<WasmInstruction>, offset:Array<WasmInstruction>,
			pointer:Array<WasmInstruction>, length:Array<WasmInstruction>):Array<WasmInstruction> {
		var index = gc.functions.get(name);
		if (index == null)
			throw new InternalError('Wasm GC boundary copy "$name" was not registered');
		return storage.concat(offset).concat(pointer).concat(length).concat([Call(index)]);
	}

	/** Runs `step` while at least `width` bytes remain, advancing the position by `width`. */
	static function loop(width:Int, step:Array<WasmInstruction>):Array<WasmInstruction> {
		var head:Array<WasmInstruction> = [
			Block(null),
			Loop(null),
			LocalGet(POSITION),
			LocalGet(LENGTH),
			I32Const(width - 1),
			I32Sub,
			I32LtS,
			I32Eqz,
			BrIf(1)
		];
		return head.concat(step).concat([
			LocalGet(POSITION),
			I32Const(width),
			I32Add,
			LocalSet(POSITION),
			Br(0),
			End,
			End
		]);
	}

	/** The array index of byte `at` past the position. */
	static function element(at:Int):Array<WasmInstruction> {
		var index:Array<WasmInstruction> = [LocalGet(STORAGE), LocalGet(OFFSET), LocalGet(POSITION), I32Add];
		return at == 0 ? index : index.concat([I32Const(at), I32Add]);
	}

	static function address():Array<WasmInstruction>
		return [LocalGet(POINTER), LocalGet(POSITION), I32Add];

	static function toLinearBody(arrayType:Int):Array<WasmInstruction> {
		var word = address();
		for (at in 0...4) {
			word = word.concat(element(at)).concat([ArrayGetUnsigned(arrayType)]);
			if (at > 0)
				word = word.concat([I32Const(at * 8), I32Shl, I32Or]);
		}
		word.push(I32Store(0));
		var byte = address().concat(element(0)).concat([ArrayGetUnsigned(arrayType), I32Store8(0)]);
		return loop(4, word).concat(loop(1, byte));
	}

	static function fromLinearBody(arrayType:Int):Array<WasmInstruction> {
		var word = address().concat([I32Load(0), LocalSet(WORD)]);
		for (at in 0...4) {
			word = word.concat(element(at)).concat([LocalGet(WORD)]);
			if (at > 0)
				word = word.concat([I32Const(at * 8), I32ShrU]);
			word.push(ArraySet(arrayType));
		}
		var byte = element(0).concat(address()).concat([I32Load8U(0), ArraySet(arrayType)]);
		return loop(4, word).concat(loop(1, byte));
	}
}
