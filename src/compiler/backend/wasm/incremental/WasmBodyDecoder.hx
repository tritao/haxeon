package compiler.backend.wasm.incremental;

import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmTypes.WasmCatchClause;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmHeapType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmRefType;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import std.bytes.Bytes;

/**
 * Reads back a body `WasmEncoder.encodeFunctionBody` wrote, so what runs over a whole module after lowering (folding identical
 * functions, merging data segments) sees a function taken from the unit store as it sees one just lowered. It reads what the
 * encoder writes and no other Wasm: a body it cannot read is an error.
 */
class WasmBodyDecoder {
	final bytes:Bytes;
	var position = 0;

	function new(bytes:Bytes)
		this.bytes = bytes;

	public static function decode(name:String, type:WasmFunctionType, bytes:Bytes):WasmFunction
		return new WasmBodyDecoder(bytes).read(name, type);

	function read(name:String, type:WasmFunctionType):WasmFunction {
		var locals:Array<WasmLocal> = [];
		for (_ in 0...u32()) {
			var count = u32(), local = valueType(byte());
			for (_ in 0...count)
				locals.push({type: local});
		}
		var body:Array<WasmInstruction> = [], converts = false, last = bytes.length - 1;
		var conversionLocal = type.parameters.length + locals.length - 1;
		while (position < last) {
			var opcode = byte();
			if (opcode == 0x1b) {
				// The encoder writes a signed truncation as five instructions, this `select` and a saturating truncation
				// (`0xfc 0x02` for i32, `0xfc 0x06` for i64), over a scratch f64 local appended after the function's;
				// any other `0x1b` is a plain `Select`.
				if (position < last && bytes.get(position) == 0xfc) {
					var saved = position;
					position++;
					var sub = u32();
					if ((sub == 2 || sub == 6) && isSignedTruncationPrefix(body, conversionLocal, sub == 6)) {
						body.splice(body.length - 5, 5);
						body.push(sub == 6 ? I64FromF64 : I32FromF64);
						converts = true;
						continue;
					}
					position = saved;
				}
				body.push(Select);
			} else {
				var negated = negatedComparison(opcode);
				if (negated == null)
					body.push(instruction(opcode));
				else {
					body.push(negated);
					body.push(I32Eqz);
				}
			}
		}
		if (position != last || byte() != 0x0b)
			throw new InternalError('Wasm unit $name does not end its body');
		if (converts)
			locals.pop();
		return new WasmFunction(name, type, locals, body);
	}

	static function isSignedTruncationPrefix(body:Array<WasmInstruction>, conversionLocal:Int, wide:Bool):Bool {
		if (body.length < 5 || conversionLocal < 0)
			return false;
		var limit = wide ? 9223372036854775808.0 : 2147483648.0, base = body.length - 5;
		return switch [body[base], body[base + 1], body[base + 2], body[base + 3], body[base + 4]] {
			case [LocalTee(a), F64Const(low), LocalGet(b), F64Const(high), F64Lt]:
				a == conversionLocal && b == conversionLocal && low == -limit && high == limit;
			default: false;
		};
	}

	/** The comparison whose result `opcode` negates, which the encoder wrote with the `i32.eqz` after it as one, or null. */
	static function negatedComparison(opcode:Int):Null<WasmInstruction>
		return switch opcode {
			case 0x47: I32Eq;
			case 0x4a: I32LeS;
			case 0x4b: I32LeU;
			case 0x4e: I32LtS;
			case 0x4f: I32LtU;
			case 0x52: I64Eq;
			case 0x55: I64LeS;
			case 0x56: I64LeU;
			case 0x59: I64LtS;
			case 0x5a: I64LtU;
			default: null;
		};

	function instruction(opcode:Int):WasmInstruction
		return switch opcode {
			case 0x00: Unreachable;
			case 0x01: Nop;
			case 0x02: Block(blockType());
			case 0x03: Loop(blockType());
			case 0x04: If(blockType());
			case 0x05: Else;
			case 0x06: Try(blockType());
			case 0x07: Catch(u32());
			case 0x08: Throw(u32());
			case 0x0b: End;
			case 0x0c: Br(u32());
			case 0x0d: BrIf(u32());
			case 0x0e:
				var targets = [for (_ in 0...u32()) u32()];
				BrTable(targets, u32());
			case 0x0f: Return;
			case 0x10: Call(u32());
			case 0x11:
				var type = u32();
				byte();
				CallIndirect(type);
			case 0x1a: Drop;
			case 0x1f:
				var result = blockType(), catches:Array<WasmCatchClause> = [];
				for (_ in 0...u32())
					if (byte() == 0) {
						var tag = u32();
						catches.push(Tag(tag, u32()));
					} else
						catches.push(CatchAll(u32()));
				TryTable(result, catches);
			case 0x20: LocalGet(u32());
			case 0x21: LocalSet(u32());
			case 0x22: LocalTee(u32());
			case 0x23: GlobalGet(u32());
			case 0x24: GlobalSet(u32());
			case 0x28: I32Load(offset());
			case 0x29: I64Load(offset());
			case 0x2a: F32Load(offset());
			case 0x2b: F64Load(offset());
			case 0x2c: I32Load8S(offset());
			case 0x2d: I32Load8U(offset());
			case 0x2e: I32Load16S(offset());
			case 0x2f: I32Load16U(offset());
			case 0x36: I32Store(offset());
			case 0x37: I64Store(offset());
			case 0x38: F32Store(offset());
			case 0x39: F64Store(offset());
			case 0x3a: I32Store8(offset());
			case 0x3b: I32Store16(offset());
			case 0x3f:
				byte();
				MemorySize;
			case 0x40:
				byte();
				MemoryGrow;
			case 0x41: I32Const(s32());
			case 0x42: I64Const(s64());
			case 0x43:
				position += 4;
				F32Const(bytes.getFloat(position - 4));
			case 0x44:
				position += 8;
				F64Const(bytes.getDouble(position - 8));
			case 0x45: I32Eqz;
			case 0x46: I32Eq;
			case 0x48: I32LtS;
			case 0x49: I32LtU;
			case 0x4c: I32LeS;
			case 0x4d: I32LeU;
			case 0x50: I64Eqz;
			case 0x51: I64Eq;
			case 0x53: I64LtS;
			case 0x54: I64LtU;
			case 0x57: I64LeS;
			case 0x58: I64LeU;
			case 0x5b: F32Eq;
			case 0x5d: F32Lt;
			case 0x5f: F32Le;
			case 0x61: F64Eq;
			case 0x63: F64Lt;
			case 0x65: F64Le;
			case 0x6a: I32Add;
			case 0x6b: I32Sub;
			case 0x6c: I32Mul;
			case 0x6d: I32DivS;
			case 0x6e: I32DivU;
			case 0x6f: I32RemS;
			case 0x70: I32RemU;
			case 0x71: I32And;
			case 0x72: I32Or;
			case 0x73: I32Xor;
			case 0x74: I32Shl;
			case 0x75: I32ShrS;
			case 0x76: I32ShrU;
			case 0x7c: I64Add;
			case 0x7d: I64Sub;
			case 0x7e: I64Mul;
			case 0x7f: I64DivS;
			case 0x80: I64DivU;
			case 0x81: I64RemS;
			case 0x82: I64RemU;
			case 0x83: I64And;
			case 0x84: I64Or;
			case 0x85: I64Xor;
			case 0x86: I64Shl;
			case 0x87: I64ShrS;
			case 0x88: I64ShrU;
			case 0x1b: Select;
			case 0x1c:
				u32(); // vec count (always 1)
				SelectTyped(valueType(byte()));
			case 0x8b: F32Abs;
			case 0x8d: F32Ceil;
			case 0x8e: F32Floor;
			case 0x8f: F32Trunc;
			case 0x90: F32Nearest;
			case 0x91: F32Sqrt;
			case 0x92: F32Add;
			case 0x93: F32Sub;
			case 0x94: F32Mul;
			case 0x95: F32Div;
			case 0x99: F64Abs;
			case 0x9b: F64Ceil;
			case 0x9c: F64Floor;
			case 0x9d: F64Trunc;
			case 0x9e: F64Nearest;
			case 0x9f: F64Sqrt;
			case 0xa0: F64Add;
			case 0xa1: F64Sub;
			case 0xa2: F64Mul;
			case 0xa3: F64Div;
			case 0xa4: F64Min;
			case 0xa5: F64Max;
			case 0xa7: I32WrapI64;
			case 0xac: I64ExtendI32S;
			case 0xad: I64ExtendI32U;
			case 0xb6: F32DemoteF64;
			case 0xb7: F64ConvertI32S;
			case 0xb8: F64ConvertI32U;
			case 0xb9: F64ConvertI64S;
			case 0xba: F64ConvertI64U;
			case 0xbb: F64PromoteF32;
			case 0xbc: I32ReinterpretF32;
			case 0xbd: I64ReinterpretF64;
			case 0xbe: F32ReinterpretI32;
			case 0xbf: F64ReinterpretI64;
			case 0xd0: RefNull(heapType(byte()));
			case 0xd1: RefIsNull;
			case 0xd3: RefEq;
			case 0xfb: gcInstruction(u32());
			case 0xfc: bulkInstruction(u32());
			default: unknown(opcode);
		}

	function gcInstruction(opcode:Int):WasmInstruction {
		if (opcode == 15)
			return ArrayLen;
		if (opcode >= 20 && opcode <= 23) {
			var type:WasmRefType = {nullable: (opcode & 1) == 1, heap: heapType(byte())};
			return opcode < 22 ? RefTest(type) : RefCast(type);
		}
		var type = u32();
		return switch opcode {
			case 0: StructNew(type);
			case 1: StructNewDefault(type);
			case 2: StructGet(type, u32());
			case 3: StructGetSigned(type, u32());
			case 4: StructGetUnsigned(type, u32());
			case 5: StructSet(type, u32());
			case 6: ArrayNew(type);
			case 7: ArrayNewDefault(type);
			case 9: ArrayNewData(type, u32());
			case 11: ArrayGet(type);
			case 12: ArrayGetSigned(type);
			case 13: ArrayGetUnsigned(type);
			case 14: ArraySet(type);
			case 16: ArrayFill(type);
			case 17: ArrayCopy(type, u32());
			default: unknown(0xfb00 | opcode);
		}
	}

	function bulkInstruction(opcode:Int):WasmInstruction {
		switch opcode {
			case 8:
				var data = u32();
				u32();
				return MemoryInit(data);
			case 9:
				return DataDrop(u32());
			case 10:
				u32();
				u32();
				return MemoryCopy;
			case 11:
				u32();
				return MemoryFill;
			default:
				return unknown(0xfc00 | opcode);
		}
	}

	function unknown(opcode:Int):WasmInstruction
		throw new InternalError('Wasm unit holds opcode $opcode, which the encoder does not write');

	function blockType():Null<WasmValueType> {
		var first = byte();
		return first == 0x40 ? null : valueType(first);
	}

	function valueType(first:Int):WasmValueType
		return switch first {
			case 0x7f: I32;
			case 0x7e: I64;
			case 0x7d: F32;
			case 0x7c: F64;
			case 0x63: Ref({nullable: true, heap: heapType(byte())});
			case 0x64: Ref({nullable: false, heap: heapType(byte())});
			default: Ref({nullable: true, heap: heapType(first)});
		}

	/** An abstract heap type is one byte, whose sign bit says it is no type index. */
	function heapType(first:Int):WasmHeapType
		return switch first {
			case 0x69: Exn;
			case 0x6a: Array;
			case 0x6b: Struct;
			case 0x6c: I31;
			case 0x6d: Eq;
			case 0x6e: Any;
			case 0x6f: Extern;
			case 0x70: Func;
			case 0x71: None;
			case 0x72: NoExtern;
			case 0x73: NoFunc;
			case 0x74: NoExn;
			default:
				position--;
				Type(s32());
		}

	inline function byte():Int
		return bytes.get(position++);

	/** A memory access's offset, after its alignment, which its opcode tells. */
	function offset():Int {
		u32();
		return u32();
	}

	function u32():Int {
		var result = 0, shift = 0;
		while (true) {
			var part = byte();
			result |= (part & 0x7f) << shift;
			if (part & 0x80 == 0)
				return result;
			shift += 7;
		}
	}

	function s32():Int {
		var result = 0, shift = 0;
		while (true) {
			var part = byte();
			result |= (part & 0x7f) << shift;
			shift += 7;
			if (part & 0x80 == 0)
				return shift < 32 && part & 0x40 != 0 ? result | (-1 << shift) : result;
		}
	}

	function s64():Int64 {
		var result = std.Int64.ofInt(0), shift = 0;
		while (true) {
			var part = byte();
			result = std.Int64.or(result, std.Int64.shl(std.Int64.ofInt(part & 0x7f), shift));
			shift += 7;
			if (part & 0x80 == 0)
				return shift < 64
					&& part & 0x40 != 0 ? std.Int64.or(result, std.Int64.shl(std.Int64.ofInt(-1), shift)) : result;
		}
	}
}
