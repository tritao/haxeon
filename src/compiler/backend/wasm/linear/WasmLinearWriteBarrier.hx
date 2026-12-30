package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmLayout;
import compiler.ir.Ir.IrType;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;

/**
 * The generational collector's write barrier: every `i32.store`, `i64.store` and `memory.copy` of the module dirties the
 * cards of what it wrote (native/wasm/heap.c). It is applied to the finished instructions, so lowered code and the
 * runtime's functions cannot miss a store. Four kinds of store need no card: a constant, which is no reference into
 * the heap; a value whose type is never a reference (`store`); a write of a shadow root frame, which every collection reads whole; and a write into a block allocated
 * since the last call, which is still young. The collector's own functions, and the linked C ones, store no reference
 * a minor collection would miss.
 */
class WasmLinearWriteBarrier {
	public static inline final RANGE_FUNCTION = "__haxeon_gc_cards";

	/**
	 * The store of a value of `type` at `offset`. One whose type is never a reference, as the collector's roots and
	 * trace tables read it, is a scalar store; every other type keeps the barrier.
	 */
	public static function store(type:IrType, offset:Int):WasmInstruction
		return switch type {
			case I8, U8: I32Store8(offset);
			case I16, U16: I32Store16(offset);
			case I32, U32, Bool, EnumTag(_): I32ScalarStore(offset);
			case I64, U64: I64ScalarStore(offset);
			case F32: F32Store(offset);
			case F64: F64Store(offset);
			default: I32Store(offset);
		};

	/** Defines `__haxeon_gc_cards(address, length)`, which dirties the cards of a copied range. */
	public static function addRangeFunction(module:WasmModule, cardTable:Int):Int {
		var builder = new WasmFunctionBuilder(RANGE_FUNCTION, {parameters: [I32, I32], results: []}),
			index = builder.register(module),
			address = builder.parameter("address", 0),
			length = builder.parameter("length", 1),
			card = builder.local("card", I32),
			last = builder.local("last", I32);
		builder.returnIfZero(length);
		builder.localGet(address);
		builder.i32Const(WasmLayout.HEAP_CARD_SHIFT);
		builder.emit(I32ShrU);
		builder.localSet(card);
		builder.localGet(address);
		builder.localGet(length);
		builder.i32Add();
		builder.i32Const(1);
		builder.i32Sub();
		builder.i32Const(WasmLayout.HEAP_CARD_SHIFT);
		builder.emit(I32ShrU);
		builder.localSet(last);
		builder.loop(builder -> {
			builder.localGet(card);
			builder.i32Const(WasmLayout.HEAP_CARD_COUNT - 1);
			builder.emit(I32And);
			builder.i32Const(1);
			builder.emit(I32Store8(cardTable));
			builder.localGet(card);
			builder.i32Const(1);
			builder.i32Add();
			builder.localTee(card);
			builder.localGet(last);
			builder.emit(I32LeS);
			builder.emit(BrIf(0));
		});
		module.setFunction(index, builder.finish());
		return index;
	}

	public static function instrument(module:WasmModule, cardTable:Int, rangeFunction:Int, allocator:Int,
			rootTop:Int):Void {
		for (position in 0...module.functions.length) {
			var fn = module.functions[position];
			if (fn.encodedBody != null || fn.name.startsWith("__haxeon_gc_") || !writes(fn.body))
				continue;
			module.setFunction(module.imports.length + position,
				barriered(fn, cardTable, rangeFunction, allocator, rootTop));
		}
	}

	static function writes(body:Array<WasmInstruction>):Bool {
		for (instruction in body)
			switch instruction {
				case I32Store(_) | I64Store(_) | MemoryCopy:
					return true;
				default:
			}
		return false;
	}

	/**
	 * The locals that only ever hold the address of this function's shadow root frame: every write of one takes the
	 * root stack's top. Coalescing may give a local other values as well, which disqualifies it.
	 */
	static function rootFrames(fn:WasmFunction, rootTop:Int):Map<Int, Bool> {
		var frames:Map<Int, Bool> = [],
			others:Map<Int, Bool> = [];
		for (position in 0...fn.body.length)
			switch fn.body[position] {
				case LocalSet(local) | LocalTee(local):
					var fromTop = position > 0 && switch fn.body[position - 1] {
						case GlobalGet(global): global == rootTop;
						default: false;
					};
					if (fromTop && local >= fn.type.parameters.length)
						frames.set(local, true);
					else
						others.set(local, true);
				default:
			}
		for (local in others.keys())
			frames.remove(local);
		return frames;
	}

	static function barriered(fn:WasmFunction, cardTable:Int, rangeFunction:Int, allocator:Int,
			rootTop:Int):WasmFunction {
		var locals:Array<WasmLocal> = fn.locals.copy(),
			body:Array<WasmInstruction> = [],
			temporaries:Map<String, Int> = [];
		function temporary(name:String, type:WasmValueType):Int {
			var index = temporaries.get(name);
			if (index != null)
				return index;
			var added = fn.type.parameters.length + locals.length;
			locals.push({type: type});
			temporaries.set(name, added);
			return added;
		}
		var frames = rootFrames(fn, rootTop),
			// The locals that hold a block allocated since the last call or branch.
			fresh:Map<Int, Bool> = [];
		function dirty(address:Int, offset:Int):Void {
			body.push(LocalGet(address));
			if (offset != 0) {
				body.push(I32Const(offset));
				body.push(I32Add);
			}
			body.push(I32Const(WasmLayout.HEAP_CARD_SHIFT));
			body.push(I32ShrU);
			body.push(I32Const(WasmLayout.HEAP_CARD_COUNT - 1));
			body.push(I32And);
			body.push(I32Const(1));
			body.push(I32Store8(cardTable));
		}
		function store(instruction:WasmInstruction, offset:Int, type:WasmValueType, name:String):Void {
			var count = body.length;
			if (count > 0)
				switch body[count - 1] {
					case I32Const(_) | I64Const(_):
						body.push(instruction);
						return;
					// Two pushes right before the store are its operands, so the address can be read again.
					case LocalGet(_) if (count > 1):
						switch body[count - 2] {
							case LocalGet(address):
								body.push(instruction);
								if (!frames.exists(address) && !fresh.exists(address))
									dirty(address, offset);
								return;
							default:
						}
					default:
				}
			var value = temporary(name, type),
				address = temporary("address", I32);
			body.push(LocalSet(value));
			body.push(LocalTee(address));
			body.push(LocalGet(value));
			body.push(instruction);
			dirty(address, offset);
		}
		for (position in 0...fn.body.length) {
			var instruction = fn.body[position];
			switch instruction {
				case LocalSet(local) | LocalTee(local):
					var young = position > 0 && switch fn.body[position - 1] {
						case Call(callee): callee == allocator;
						case LocalGet(source): fresh.exists(source);
						default: false;
					};
					if (young)
						fresh.set(local, true);
					else
						fresh.remove(local);
				// A call may collect, after which the block is old, and a branch may join paths that did.
				case Call(_) | CallIndirect(_) | Block(_) | Loop(_) | If(_) | Else | End | Try(_) | TryTable(_,
					_) | Catch(_):
					fresh.clear();
				default:
			}
			switch instruction {
				case I32Store(offset):
					store(instruction, offset, I32, "value32");
				case I64Store(offset):
					store(instruction, offset, I64, "value64");
				case MemoryCopy:
					var length = temporary("length", I32),
						source = temporary("source", I32),
						destination = temporary("address", I32);
					body.push(LocalSet(length));
					body.push(LocalSet(source));
					body.push(LocalTee(destination));
					body.push(LocalGet(source));
					body.push(LocalGet(length));
					body.push(MemoryCopy);
					body.push(LocalGet(destination));
					body.push(LocalGet(length));
					body.push(Call(rangeFunction));
				default:
					body.push(instruction);
			}
		}
		return WasmFunctionBuilder.fromRaw(fn.name, fn.type, locals, body);
	}
}
