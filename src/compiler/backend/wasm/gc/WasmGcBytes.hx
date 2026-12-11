package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.ir.model.Ir.IrValue;

/** Wasm GC byte buffers: Bytes, struct byte views and their checked reads and writes, for WasmGcRepresentation. */
@:allow(compiler.backend.wasm.gc.WasmGcAggregates)
@:allow(compiler.backend.wasm.gc.WasmGcRepresentation)
class WasmGcBytes {
	final representation:WasmGcRepresentation;
	final gc:WasmGcContext;
	final plan:WasmGcTypePlan;

	public function new(representation:WasmGcRepresentation) {
		this.representation = representation;
		gc = representation.gc;
		plan = representation.plan;
	}

	/** Lowers a Bytes or struct-view runtime call inline, or returns UseDefault for any other call. */
	function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		if (name == "__bytes_alloc") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case I32: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Bytes.alloc signature");
			return bytesAlloc(argumentLocals[0], outputLocal);
		}
		if (name == "__bytes_of_string") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Bytes.ofString signature");
			return bytesFromString(argumentLocals[0], outputLocal);
		}
		// Wasm strings are UTF-8 already: their length is the UTF-8 size, and writing one into bytes is a copy.
		if (name == "__bytes_set_utf8") {
			if (!compiler.ir.verify.IrVerifier.sameType(output.type, Void)
				|| arguments.length != 3
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[0].type, ManagedBytes)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[1].type, I32)
				|| !compiler.ir.verify.IrVerifier.sameType(arguments[2].type, Bytes)
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes UTF-8 write signature");
			var length = representation.allocateLocal(I32);
			var body:Array<WasmInstruction> = [
				LocalGet(argumentLocals[2]),
				StructGet(plan.bytesTypeIndex, 2),
				LocalSet(length)
			];
			body = body.concat(checkedByteRange(plan.managedBytesTypeIndex, argumentLocals[0], argumentLocals[1],
				length));
			return body.concat([
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(argumentLocals[1]),
				I32Add,
				LocalGet(argumentLocals[2]),
				StructGet(plan.bytesTypeIndex, 0),
				LocalGet(argumentLocals[2]),
				StructGet(plan.bytesTypeIndex, 1),
				LocalGet(length),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)
			]);
		}
		if (name == "__bytes_length") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Bytes.length signature");
			return [
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 2),
				LocalSet(outputLocal)
			];
		}
		if (name == "__bytes_get") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC Bytes.get signature");
			// -1 outside the bytes, which no byte is: std.bytes.BytesBounds.get throws on it.
			return insideBytes(argumentLocals[0], argumentLocals[1], 1,
				managedByteGet(argumentLocals[0], argumentLocals[1], outputLocal), I32Const(-1), outputLocal);
		}
		if (name == "__bytes_try_set") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes.set signature");
			return insideBytes(argumentLocals[0], argumentLocals[1], 1,
				managedByteSet(argumentLocals[0], argumentLocals[1], argumentLocals[2]).concat([
					I32Const(1),
					LocalSet(outputLocal)
				]),
				I32Const(0), outputLocal);
		}
		if (name == "__bytes_try_blit") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			})
				|| arguments.length != 5
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[3].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[4].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 5)
				throw new InternalError("Invalid Wasm GC Bytes.blit signature");
			var body = byteRangeOutside(argumentLocals[0], argumentLocals[1], argumentLocals[4])
				.concat(byteRangeOutside(argumentLocals[2], argumentLocals[3], argumentLocals[4]))
				.concat([I32Or, If(null), I32Const(0), LocalSet(outputLocal), Else]);
			return body.concat([
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(argumentLocals[1]),
				I32Add,
				LocalGet(argumentLocals[2]),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(argumentLocals[2]),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(argumentLocals[3]),
				I32Add,
				LocalGet(argumentLocals[4]),
				ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
				I32Const(1),
				LocalSet(outputLocal),
				End
			]);
		}
		if (name == "getI8" || name == "getU8" || name == "getI16" || name == "getU16") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI small integer getter signature");
			var width = name == "getI8" || name == "getU8" ? 8 : 16,
				signed = name == "getI8" || name == "getI16";
			var body = managedByteGet(argumentLocals[0], argumentLocals[1], outputLocal);
			if (width == 16) {
				// Little-endian, like the C records these fields belong to.
				var high = representation.allocateLocal(I32), next = representation.allocateLocal(I32);
				body = body.concat([LocalGet(argumentLocals[1]), I32Const(1), I32Add, LocalSet(next)])
					.concat(managedByteGet(argumentLocals[0], next, high))
					.concat([
						LocalGet(outputLocal),
						LocalGet(high),
						I32Const(8),
						I32Shl,
						I32Or,
						LocalSet(outputLocal)
					]);
			}
			if (signed)
				body = body.concat([
					LocalGet(outputLocal),
					I32Const(32 - width),
					I32Shl,
					I32Const(32 - width),
					I32ShrS,
					LocalSet(outputLocal)
				]);
			return body;
		}
		if (name == "setI8" || name == "setU8" || name == "setI16" || name == "setU16") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI small integer setter signature");
			// Byte-array stores keep the low eight bits of the value.
			var body = managedByteSet(argumentLocals[0], argumentLocals[1], argumentLocals[2]);
			if (name == "setI16" || name == "setU16") {
				var high = representation.allocateLocal(I32), next = representation.allocateLocal(I32);
				body = body.concat([
					LocalGet(argumentLocals[2]),
					I32Const(8),
					I32ShrU,
					LocalSet(high),
					LocalGet(argumentLocals[1]),
					I32Const(1),
					I32Add,
					LocalSet(next)
				]).concat(managedByteSet(argumentLocals[0], next, high));
			}
			return body;
		}
		if (name == "__bytes_get_i32" || name == "getI32") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC Bytes.getInt32 signature");
			var body = managedByteGetI32(argumentLocals[0], argumentLocals[1], outputLocal);
			return name == "getI32" ? body : insideBytes(argumentLocals[0], argumentLocals[1], 4, body, I32Const(0),
				outputLocal);
		}
		if (name == "__bytes_try_set_i32" || name == "setI32") {
			if ((switch (output.type) {
				case Void: name != "setI32";
				case Bool: name == "setI32";
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes.setInt32 signature");
			return checkedWrite(name == "setI32", argumentLocals[0], argumentLocals[1], 4,
				managedByteSetI32(argumentLocals[0], argumentLocals[1], argumentLocals[2]), outputLocal);
		}
		if (name == "__bytes_try_set_float" || name == "setF32") {
			if ((switch (output.type) {
				case Void: name != "setF32";
				case Bool: name == "setF32";
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case F64: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes.setFloat signature");
			var floatBitsLocal = representation.allocateLocal(I32);
			return checkedWrite(name == "setF32", argumentLocals[0], argumentLocals[1], 4, [
				LocalGet(argumentLocals[2]),
				F32DemoteF64,
				I32ReinterpretF32,
				LocalSet(floatBitsLocal)
			].concat(managedByteSetI32(argumentLocals[0], argumentLocals[1], floatBitsLocal)), outputLocal);
		}
		if (name == "getI64") {
			if ((switch (output.type) {
				case I64: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI i64 getter signature");
			return managedByteGetI64(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name == "setI64") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I64: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI i64 setter signature");
			return managedByteSetI64(argumentLocals[0], argumentLocals[1], argumentLocals[2]);
		}
		if (name == "__bytes_get_float" || name == "getF32") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI f32 getter signature");
			var bits = representation.allocateLocal(I32),
				body = managedByteGetI32(argumentLocals[0], argumentLocals[1], bits)
					.concat([LocalGet(bits), F32ReinterpretI32, F64PromoteF32, LocalSet(outputLocal)]);
			return name == "getF32" ? body : insideBytes(argumentLocals[0], argumentLocals[1], 4, body, F64Const(0),
				outputLocal);
		}
		if (name == "__bytes_get_double" || name == "getF64") {
			if ((switch (output.type) {
				case F64: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI f64 getter signature");
			var bits = representation.allocateLocal(I64),
				body = managedByteGetI64(argumentLocals[0], argumentLocals[1], bits)
					.concat([LocalGet(bits), F64ReinterpretI64, LocalSet(outputLocal)]);
			return name == "getF64" ? body : insideBytes(argumentLocals[0], argumentLocals[1], 8, body, F64Const(0),
				outputLocal);
		}
		if (name == "__bytes_try_set_double" || name == "setF64") {
			if ((switch (output.type) {
				case Void: name != "setF64";
				case Bool: name == "setF64";
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case F64: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI f64 setter signature");
			var bits = representation.allocateLocal(I64);
			return checkedWrite(name == "setF64", argumentLocals[0], argumentLocals[1], 8, [
				LocalGet(argumentLocals[2]),
				I64ReinterpretF64,
				LocalSet(bits)
			].concat(managedByteSetI64(argumentLocals[0], argumentLocals[1], bits)),
				outputLocal);
		}
		if (name == "structCopy") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 4
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[3].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 4)
				throw new InternalError("Invalid Wasm GC HXI struct copy signature");
			return managedBytesCopy(argumentLocals[0], argumentLocals[1], argumentLocals[2], argumentLocals[3]);
		}
		if (name == "structCopyPointer") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			})
				|| arguments.length != 4
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[3].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 4)
				throw new InternalError("Invalid Wasm GC HXI pointer copy signature");
			return managedBytesCopyPointer(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		if (name == "structSetBorrowedBytes") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI borrowed-byte field setter signature");
			var rootsType = plan.arrayType(ManagedBytes),
				rootsLocal = representation.allocateLocal(representation.valueType(Array(ManagedBytes))),
				indexLocal = representation.allocateLocal(I32),
				tokenLocal = representation.allocateLocal(I32),
				body:Array<WasmInstruction> = [
					LocalGet(argumentLocals[2]),
					RefIsNull,
					If(null),
					I32Const(0),
					LocalSet(tokenLocal),
					Else
				];
			body = body.concat([
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 3),
				RefCast({nullable: false, heap: Type(rootsType)}),
				LocalSet(rootsLocal),
				LocalGet(argumentLocals[1]),
				I32Const(2),
				I32ShrU,
				I32Const(1),
				I32Add,
				LocalTee(indexLocal),
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayLengthFieldIndex()),
				I32LtS,
				I32Eqz,
				If(null)
			]);
			body = body.concat(trapInstructions(InvalidRootStorage));
			body = body.concat([
				End,
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(plan.arrayStorageType(ManagedBytes))}),
				LocalGet(indexLocal),
				ArrayGet(plan.arrayStorageType(ManagedBytes)),
				LocalGet(argumentLocals[2]),
				RefEq,
				I32Eqz,
				If(null)
			]);
			body = body.concat(trapInstructions(InvalidRootStorage));
			body = body.concat([End, I32Const(-2147483648), LocalGet(indexLocal), I32Or, LocalSet(tokenLocal)]);
			body.push(End);
			body = body.concat(managedByteSetI32(argumentLocals[0], argumentLocals[1], tokenLocal));
			return body;
		}
		if (name == "structUtf8Copy") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case Bytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC HXI UTF-8 copy signature");
			return managedBytesFromUtf8String(argumentLocals[0], outputLocal);
		}
		if (name == "structSetUtf8") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			})
				|| arguments.length != 4
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case Bytes: false;
				default: true;
			})
				|| (switch (arguments[3].type) {
				case Bool: false;
				default: true;
			})
				|| argumentLocals.length != 4)
				throw new InternalError("Invalid Wasm GC HXI UTF-8 field setter signature");
			var rootsType = plan.arrayType(ManagedBytes),
				rootsStorageType = plan.arrayStorageType(ManagedBytes),
				rootsLocal = representation.allocateLocal(representation.valueType(Array(ManagedBytes))),
				indexLocal = representation.allocateLocal(I32),
				utf8Local = representation.allocateLocal(representation.valueType(ManagedBytes)),
				tokenLocal = representation.allocateLocal(I32),
				body:Array<WasmInstruction> = [
					LocalGet(argumentLocals[0]),
					StructGet(plan.managedBytesTypeIndex, 3),
					RefCast({
						nullable: false,
						heap: Type(rootsType)
					}),
					LocalSet(rootsLocal),
					LocalGet(argumentLocals[1]),
					I32Const(2),
					I32ShrU,
					I32Const(1),
					I32Add,
					LocalSet(indexLocal),
					LocalGet(indexLocal),
					LocalGet(rootsLocal),
					StructGet(rootsType, WasmGcTypePlan.arrayLengthFieldIndex()),
					I32LtS,
					I32Eqz,
					If(null)
				];
			body = body.concat(trapInstructions(InvalidRootStorage));
			body = body.concat([
				End,
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(rootsStorageType)}),
				LocalGet(indexLocal),
				RefNull(Type(plan.managedBytesTypeIndex)),
				ArraySet(rootsStorageType),
				LocalGet(argumentLocals[2]),
				RefIsNull,
				If(null),
				LocalGet(argumentLocals[3]),
				I32Eqz,
				If(null)
			]);
			body = body.concat(trapInstructions(InvalidRootStorage));
			body = body.concat([End, I32Const(0), LocalSet(tokenLocal), Else]);
			body = body.concat(managedBytesFromUtf8String(argumentLocals[2], utf8Local));
			body = body.concat([
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(rootsStorageType)}),
				LocalGet(indexLocal),
				LocalGet(utf8Local),
				ArraySet(rootsStorageType),
				I32Const(-2147483648),
				LocalGet(indexLocal),
				I32Or,
				LocalSet(tokenLocal),
				End
			]);
			body = body.concat(managedByteSetI32(argumentLocals[0], argumentLocals[1], tokenLocal));
			return body;
		}
		if (name == "__bytes_view" || name == "structSlice" || name == "__bytes_sub") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError('Invalid Wasm GC $name signature');
			return name == "__bytes_view"
				|| name == "structSlice" ? managedBytesView(argumentLocals[0], argumentLocals[1], argumentLocals[2],
				outputLocal) : managedBytesSub(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		if (name == "__bytes_compare") {
			if ((switch (output.type) {
				case I32: false;
				default: true;
			})
				|| arguments.length != 2
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC Bytes.compare signature");
			return managedBytesCompare(argumentLocals[0], argumentLocals[1], outputLocal);
		}
		if (name == "__bytes_to_string") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			}) || arguments.length != 1 || (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC Bytes.toString signature");
			return managedBytesToString(argumentLocals[0], outputLocal);
		}
		if (name == "__bytes_get_string") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			})
				|| arguments.length != 3
				|| (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			})
				|| (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC Bytes.getString signature");
			return managedBytesGetString(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
		}
		return UseDefault;
	}

	/** Traps unless the index is in range; a length is never negative, so one unsigned compare also rejects a negative index. */
	function checkedIndex(indexLocal:Int, arrayLocal:Int, wrapperType:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [
			LocalGet(indexLocal),
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtU,
			I32Eqz,
			If(null)
		];
		body = body.concat(trapInstructions(IndexOutOfBounds));
		body.push(End);
		return body;
	}

	/** Fails a runtime check with `failure` (`WasmGcContext.failure`). */
	function trapInstructions(failure:WasmRuntimeFailure):Array<WasmInstruction>
		return gc.failure(failure, representation.functionState().exceptionTag);

	function bytesAlloc(lengthLocal:Int, destination:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions(NegativeByteLength));
		body = body.concat([
			End,
			LocalGet(lengthLocal),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			I32Const(0),
			LocalGet(lengthLocal),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function bytesFromString(stringLocal:Int, destination:Int):Array<WasmInstruction> {
		var length = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return [
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(length),
			LocalGet(length),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(length),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		];
	}

	function managedBytesFromUtf8String(stringLocal:Int, destination:Int):Array<WasmInstruction> {
		var length = representation.allocateLocal(I32),
			size = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return [
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(length),
			LocalGet(length),
			I32Const(1),
			I32Add,
			LocalSet(size),
			LocalGet(size),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(length),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			LocalGet(length),
			I32Const(0),
			ArraySet(plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(size),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		];
	}

	function managedByteGet(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction> {
		var body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 1);
		body = body.concat([
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(indexLocal),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function managedByteSet(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 1);
		body = body.concat([
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(indexLocal),
			I32Add,
			LocalGet(valueLocal),
			ArraySet(plan.byteArrayTypeIndex)
		]);
		return body;
	}

	function managedByteGetI32(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 4);
		for (byteIndex in 0...4) {
			body = body.concat([
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(indexLocal),
				I32Add,
				I32Const(byteIndex),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex)
			]);
			if (byteIndex > 0)
				body = body.concat([I32Const(byteIndex * 8), I32Shl]);
			if (byteIndex > 0)
				body.push(I32Or);
		}
		body.push(LocalSet(destination));
		return body;
	}

	function managedByteSetI32(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 4);
		for (byteIndex in 0...4) {
			body = body.concat([
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(indexLocal),
				I32Add,
				I32Const(byteIndex),
				I32Add,
				LocalGet(valueLocal)
			]);
			if (byteIndex > 0)
				body = body.concat([I32Const(byteIndex * 8), I32ShrU]);
			body.push(ArraySet(plan.byteArrayTypeIndex));
		}
		return body;
	}

	function managedByteGetI64(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction> {
		var low = representation.allocateLocal(I32),
			high = representation.allocateLocal(I32),
			highOffset = representation.allocateLocal(I32),
			body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 8);
		body = body.concat(managedByteGetI32(bytesLocal, indexLocal, low));
		body = body.concat([LocalGet(indexLocal), I32Const(4), I32Add, LocalSet(highOffset)]);
		body = body.concat(managedByteGetI32(bytesLocal, highOffset, high));
		body = body.concat([
			LocalGet(low),
			I64ExtendI32U,
			LocalGet(high),
			I64ExtendI32U,
			I64Const(32),
			I64Shl,
			I64Or,
			LocalSet(destination)
		]);
		return body;
	}

	function managedByteSetI64(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var low = representation.allocateLocal(I32),
			high = representation.allocateLocal(I32),
			highOffset = representation.allocateLocal(I32),
			body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 8);
		body = body.concat([
			LocalGet(valueLocal),
			I32WrapI64,
			LocalSet(low),
			LocalGet(valueLocal),
			I64Const(32),
			I64ShrU,
			I32WrapI64,
			LocalSet(high),
			LocalGet(indexLocal),
			I32Const(4),
			I32Add,
			LocalSet(highOffset)
		]);
		body = body.concat(managedByteSetI32(bytesLocal, indexLocal, low));
		body = body.concat(managedByteSetI32(bytesLocal, highOffset, high));
		return body;
	}

	function managedBytesView(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int,
			destination:Int):Array<WasmInstruction> {
		var body = checkedByteRange(plan.managedBytesTypeIndex, bytesLocal, offsetLocal, lengthLocal);
		body = body.concat([
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(offsetLocal),
			I32Add,
			LocalGet(lengthLocal),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function managedBytesSub(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int, destination:Int):Array<WasmInstruction> {
		var body = checkedByteRange(plan.managedBytesTypeIndex, bytesLocal, offsetLocal, lengthLocal),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		body = body.concat([
			LocalGet(lengthLocal),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(offsetLocal),
			I32Add,
			LocalGet(lengthLocal),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(lengthLocal),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function managedBytesCopy(destinationLocal:Int, destinationOffsetLocal:Int, sourceLocal:Int,
			lengthLocal:Int):Array<WasmInstruction> {
		var sourceOffsetLocal = representation.allocateLocal(I32),
			body = checkedByteRange(plan.managedBytesTypeIndex, destinationLocal, destinationOffsetLocal, lengthLocal);
		body.push(I32Const(0));
		body.push(LocalSet(sourceOffsetLocal));
		body = body.concat(checkedByteRange(plan.managedBytesTypeIndex, sourceLocal, sourceOffsetLocal, lengthLocal));
		body = body.concat([
			LocalGet(destinationLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(destinationLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(destinationOffsetLocal),
			I32Add,
			LocalGet(sourceLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(sourceLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(sourceOffsetLocal),
			I32Add,
			LocalGet(lengthLocal),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)
		]);
		return body;
	}

	function managedBytesCopyPointer(bytesLocal:Int, pointerOffsetLocal:Int, lengthOffsetLocal:Int,
			destination:Int):Array<WasmInstruction> {
		var pointer = representation.allocateLocal(I32),
			length = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			index = representation.allocateLocal(I32),
			body = managedByteGetI32(bytesLocal, pointerOffsetLocal, pointer);
		body = body.concat(managedByteGetI32(bytesLocal, lengthOffsetLocal, length));
		body = body.concat([LocalGet(length), I32Const(0), I32LtS, If(null)]);
		body = body.concat(trapInstructions(NegativeByteLength));
		body = body.concat([
			End,
			LocalGet(length),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			I32Const(0),
			LocalSet(index),
			Block(null),
			Loop(null),
			LocalGet(index),
			LocalGet(length),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(storage),
			LocalGet(index),
			LocalGet(pointer),
			LocalGet(index),
			I32Add,
			I32Load8U(0),
			ArraySet(plan.byteArrayTypeIndex),
			LocalGet(index),
			I32Const(1),
			I32Add,
			LocalSet(index),
			Br(0),
			End,
			End,
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
		return body;
	}

	function managedBytesCompare(leftLocal:Int, rightLocal:Int, destination:Int):Array<WasmInstruction> {
		var leftLength = representation.allocateLocal(I32),
			rightLength = representation.allocateLocal(I32),
			index = representation.allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 2),
				LocalSet(leftLength),
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 2),
				LocalSet(rightLength),
				I32Const(0),
				LocalSet(destination),
				I32Const(0),
				LocalSet(index),
				Block(null),
				Loop(null),
				LocalGet(index),
				LocalGet(leftLength),
				I32LtS,
				I32Eqz,
				LocalGet(index),
				LocalGet(rightLength),
				I32LtS,
				I32Eqz,
				I32Or,
				BrIf(1),
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I32LtS,
				If(null),
				I32Const(-1),
				LocalSet(destination),
				Br(2),
				End,
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(rightLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 0),
				LocalGet(leftLocal),
				StructGet(plan.managedBytesTypeIndex, 1),
				LocalGet(index),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex),
				I32LtS,
				If(null),
				I32Const(1),
				LocalSet(destination),
				Br(2),
				End,
				LocalGet(index),
				I32Const(1),
				I32Add,
				LocalSet(index),
				Br(0),
				End,
				End
			];
		body = body.concat([
			LocalGet(destination),
			I32Eqz,
			If(null),
			LocalGet(leftLength),
			LocalGet(rightLength),
			I32LtS,
			If(null),
			I32Const(-1),
			LocalSet(destination),
			Else,
			LocalGet(rightLength),
			LocalGet(leftLength),
			I32LtS,
			If(null),
			I32Const(1),
			LocalSet(destination),
			End,
			End,
			End
		]);
		return body;
	}

	function managedBytesToString(bytesLocal:Int, destination:Int):Array<WasmInstruction> {
		var length = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return [
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			LocalSet(length),
			LocalGet(length),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(length),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			I32Const(0),
			StructNew(plan.bytesTypeIndex),
			LocalSet(destination)
		].concat(representation.strings.countUnits(destination));
	}

	/** A string of `length` zero bytes; an ASCII string counts as many UTF-16 units as bytes. */
	function asciiString(lengthLocal:Int, destination:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions(NegativeByteLength));
		return body.concat([
			End,
			LocalGet(lengthLocal),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			I32Const(0),
			LocalGet(lengthLocal),
			LocalGet(lengthLocal),
			StructNew(plan.bytesTypeIndex),
			LocalSet(destination)
		]);
	}

	function managedBytesGetString(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int,
			destination:Int):Array<WasmInstruction> {
		var body = checkedByteRange(plan.managedBytesTypeIndex, bytesLocal, offsetLocal, lengthLocal),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		body = body.concat([
			LocalGet(lengthLocal),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			LocalGet(storage),
			I32Const(0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(offsetLocal),
			I32Add,
			LocalGet(lengthLocal),
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
			LocalGet(storage),
			I32Const(0),
			LocalGet(lengthLocal),
			I32Const(0),
			StructNew(plan.bytesTypeIndex),
			LocalSet(destination)
		]).concat(representation.strings.countUnits(destination));
		return body;
	}

	function checkedByteRange(wrapperType:Int, bytesLocal:Int, offsetLocal:Int,
			lengthLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(offsetLocal), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions(BytesOutOfBounds));
		body = body.concat([End, LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)]);
		body = body.concat(trapInstructions(BytesOutOfBounds));
		body = body.concat([
			End,
			LocalGet(bytesLocal),
			StructGet(wrapperType, 2),
			LocalGet(lengthLocal),
			I32LtS,
			If(null)
		]);
		body = body.concat(trapInstructions(BytesOutOfBounds));
		body = body.concat([
			End,
			LocalGet(bytesLocal),
			StructGet(wrapperType, 2),
			LocalGet(lengthLocal),
			I32Sub,
			LocalGet(offsetLocal),
			I32LtS,
			If(null)
		]);
		body = body.concat(trapInstructions(BytesOutOfBounds));
		body.push(End);
		return body;
	}

	/** Pushes whether `width` bytes at `indexLocal` are outside the bytes. */
	function byteIndexOutside(bytesLocal:Int, indexLocal:Int, width:Int):Array<WasmInstruction>
		return [
			LocalGet(indexLocal),
			I32Const(0),
			I32LtS,
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			I32Const(width),
			I32Sub,
			LocalGet(indexLocal),
			I32LtS,
			I32Or
		];

	/** Pushes whether `lengthLocal` bytes at `offsetLocal` are outside the bytes. */
	function byteRangeOutside(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(offsetLocal),
			I32Const(0),
			I32LtS,
			LocalGet(lengthLocal),
			I32Const(0),
			I32LtS,
			I32Or,
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			LocalGet(offsetLocal),
			I32Sub,
			LocalGet(lengthLocal),
			I32LtS,
			I32Or
		];

	/** `body` when `width` bytes at `indexLocal` are inside the bytes, else `outside` into `destination`: Haxe's Bytes read 0 there. */
	function insideBytes(bytesLocal:Int, indexLocal:Int, width:Int, body:Array<WasmInstruction>,
			outside:WasmInstruction,
			destination:Int):Array<WasmInstruction>
		return byteIndexOutside(bytesLocal, indexLocal, width).concat([If(null), outside, LocalSet(destination), Else])
			.concat(body).concat([End]);

	/**
	 * A write of `width` bytes at `indexLocal`: an HXI accessor's traps outside the bytes; a Bytes writer's stores nothing there and
	 * sets `destination` to whether it stored, for the caller to throw Haxe's OutsideBounds.
	 */
	function checkedWrite(trapping:Bool, bytesLocal:Int, indexLocal:Int, width:Int, body:Array<WasmInstruction>,
			destination:Int):Array<WasmInstruction>
		return trapping ? body : insideBytes(bytesLocal, indexLocal, width, body.concat([
			I32Const(1),
			LocalSet(destination)
		]),
			I32Const(0), destination);

	function checkedByteIndex(wrapperType:Int, bytesLocal:Int, indexLocal:Int, width:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(indexLocal), I32Const(0), I32LtS, If(null)];
		body = body.concat(trapInstructions(BytesOutOfBounds));
		body = body.concat([
			End,
			LocalGet(bytesLocal),
			StructGet(wrapperType, 2),
			I32Const(width),
			I32LtS,
			If(null)
		]);
		body = body.concat(trapInstructions(BytesOutOfBounds));
		body = body.concat([
			End,
			LocalGet(bytesLocal),
			StructGet(wrapperType, 2),
			I32Const(width),
			I32Sub,
			LocalGet(indexLocal),
			I32LtS,
			If(null)
		]);
		body = body.concat(trapInstructions(BytesOutOfBounds));
		body.push(End);
		return body;
	}
}
