package compiler.backend.wasm.gc;

import compiler.backend.wasm.WasmBytesSupport;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.WasmRuntimeSupport;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.ir.Ir.IrValue;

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
		return switch name {
			case "__bytes_alloc":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, ManagedBytes, [I32],
					"Invalid Wasm GC Bytes.alloc signature");
				bytesAlloc(argumentLocals[0], outputLocal);
			case "__bytes_of_string":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, ManagedBytes, [Bytes],
					"Invalid Wasm GC Bytes.ofString signature");
				bytesFromString(argumentLocals[0], outputLocal);
			// Wasm strings are UTF-8 already: their length is the UTF-8 size, and writing one into bytes is a copy.
			case "__bytes_set_utf8":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void, [ManagedBytes, I32, Bytes],
					"Invalid Wasm GC Bytes UTF-8 write signature");
				var length = representation.allocateLocal(I32);
				[
					LocalGet(argumentLocals[2]),
					StructGet(plan.bytesTypeIndex, 2),
					LocalSet(length)
				].concat(checkedByteRange(plan.managedBytesTypeIndex, argumentLocals[0], argumentLocals[1], length))
					.concat(managedByteSlice(argumentLocals[0], argumentLocals[1]))
					.concat([
						LocalGet(argumentLocals[2]),
						StructGet(plan.bytesTypeIndex, 0),
						LocalGet(argumentLocals[2]),
						StructGet(plan.bytesTypeIndex, 1),
						LocalGet(length),
						ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)
					]);
			case "__bytes_length":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [ManagedBytes],
					"Invalid Wasm GC Bytes.length signature");
				[
					LocalGet(argumentLocals[0]),
					StructGet(plan.managedBytesTypeIndex, 2),
					LocalSet(outputLocal)
				];
			case "__bytes_get":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [ManagedBytes, I32],
					"Invalid Wasm GC Bytes.get signature");
				// -1 outside the bytes, which no byte is: std.bytes.BytesBounds.get throws on it.
				insideBytes(argumentLocals[0], argumentLocals[1], 1,
					uncheckedByteGet(argumentLocals[0], argumentLocals[1], outputLocal), I32Const(-1), outputLocal);
			case "__bytes_try_set":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Bool, [ManagedBytes, I32, I32],
					"Invalid Wasm GC Bytes.set signature");
				insideBytes(argumentLocals[0], argumentLocals[1], 1,
					uncheckedByteSet(argumentLocals[0], argumentLocals[1], argumentLocals[2]).concat([
						I32Const(1),
						LocalSet(outputLocal)
					]), I32Const(0), outputLocal);
			case "__bytes_try_blit":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Bool,
					[ManagedBytes, I32, ManagedBytes, I32, I32], "Invalid Wasm GC Bytes.blit signature");
				byteRangeOutside(argumentLocals[0], argumentLocals[1], argumentLocals[4])
					.concat(byteRangeOutside(argumentLocals[2], argumentLocals[3], argumentLocals[4]))
					.concat([I32Or, If(null), I32Const(0), LocalSet(outputLocal), Else])
					.concat(managedByteSlice(argumentLocals[0], argumentLocals[1]))
					.concat(managedByteSlice(argumentLocals[2], argumentLocals[3]))
					.concat([
						LocalGet(argumentLocals[4]),
						ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex),
						I32Const(1),
						LocalSet(outputLocal),
						End
					]);
			case "getI8", "getU8", "getI16", "getU16":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [ManagedBytes, I32],
					"Invalid Wasm GC HXI small integer getter signature");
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
				body;
			case "setI8", "setU8", "setI16", "setU16":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void, [ManagedBytes, I32, I32],
					"Invalid Wasm GC HXI small integer setter signature");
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
				body;
			case "getI32":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I32, [ManagedBytes, I32],
					"Invalid Wasm GC HXI i32 getter signature");
				managedByteGetI32(argumentLocals[0], argumentLocals[1], outputLocal);
			case "setI32":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void, [ManagedBytes, I32, I32],
					"Invalid Wasm GC HXI i32 setter signature");
				managedByteSetI32(argumentLocals[0], argumentLocals[1], argumentLocals[2]);
			case "setF32":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void, [ManagedBytes, I32, F64],
					"Invalid Wasm GC HXI f32 setter signature");
				var floatBitsLocal = representation.allocateLocal(I32);
				[
					LocalGet(argumentLocals[2]),
					F32DemoteF64,
					I32ReinterpretF32,
					LocalSet(floatBitsLocal)
				].concat(managedByteSetI32(argumentLocals[0], argumentLocals[1], floatBitsLocal));
			case "getI64":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, I64, [ManagedBytes, I32],
					"Invalid Wasm GC HXI i64 getter signature");
				managedByteGetI64(argumentLocals[0], argumentLocals[1], outputLocal);
			case "setI64":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void, [ManagedBytes, I32, I64],
					"Invalid Wasm GC HXI i64 setter signature");
				managedByteSetI64(argumentLocals[0], argumentLocals[1], argumentLocals[2]);
			case "getF32":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, F64, [ManagedBytes, I32],
					"Invalid Wasm GC HXI f32 getter signature");
				var bits = representation.allocateLocal(I32);
				managedByteGetI32(argumentLocals[0], argumentLocals[1], bits)
					.concat([LocalGet(bits), F32ReinterpretI32, F64PromoteF32, LocalSet(outputLocal)]);
			case "getF64":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, F64, [ManagedBytes, I32],
					"Invalid Wasm GC HXI f64 getter signature");
				var bits = representation.allocateLocal(I64);
				managedByteGetI64(argumentLocals[0], argumentLocals[1], bits)
					.concat([LocalGet(bits), F64ReinterpretI64, LocalSet(outputLocal)]);
			case "setF64":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void, [ManagedBytes, I32, F64],
					"Invalid Wasm GC HXI f64 setter signature");
				var bits = representation.allocateLocal(I64);
				[
					LocalGet(argumentLocals[2]),
					I64ReinterpretF64,
					LocalSet(bits)
				].concat(managedByteSetI64(argumentLocals[0], argumentLocals[1], bits));
			case "structCopy":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void,
					[ManagedBytes, I32, ManagedBytes, I32], "Invalid Wasm GC HXI struct copy signature");
				managedBytesCopy(argumentLocals[0], argumentLocals[1], argumentLocals[2], argumentLocals[3]);
			case "structCopyPointer":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, ManagedBytes,
					[ManagedBytes, I32, I32, I32], "Invalid Wasm GC HXI pointer copy signature");
				managedBytesCopyPointer(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
			case "structSetBorrowedBytes":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void,
					[ManagedBytes, I32, ManagedBytes], "Invalid Wasm GC HXI borrowed-byte field setter signature");
				structSetBorrowedBytes(argumentLocals[0], argumentLocals[1], argumentLocals[2]);
			case "structUtf8Copy":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, ManagedBytes, [Bytes],
					"Invalid Wasm GC HXI UTF-8 copy signature");
				managedBytesFromUtf8String(argumentLocals[0], outputLocal);
			case "structSetUtf8":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Void,
					[ManagedBytes, I32, Bytes, Bool], "Invalid Wasm GC HXI UTF-8 field setter signature");
				structSetUtf8(argumentLocals[0], argumentLocals[1], argumentLocals[2], argumentLocals[3]);
			case "__bytes_view", "structSlice":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, ManagedBytes,
					[ManagedBytes, I32, I32], 'Invalid Wasm GC $name signature');
				managedBytesView(argumentLocals[0], argumentLocals[1], argumentLocals[2], outputLocal);
			case "__bytes_to_string":
				WasmRuntimeSupport.expectSignature(output, arguments, argumentLocals, Bytes, [ManagedBytes],
					"Invalid Wasm GC Bytes.toString signature");
				managedBytesToString(argumentLocals[0], outputLocal);
			default: UseDefault;
		};
	}

	function structSetBorrowedBytes(bytesLocal:Int, offsetLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var rootsType = plan.arrayType(ManagedBytes),
			rootsStorageType = plan.arrayStorageType(ManagedBytes),
			rootsLocal = representation.allocateLocal(representation.valueType(Array(ManagedBytes))),
			indexLocal = representation.allocateLocal(I32),
			tokenLocal = representation.allocateLocal(I32);
		var body:Array<WasmInstruction> = [
			LocalGet(valueLocal),
			RefIsNull,
			If(null),
			I32Const(0),
			LocalSet(tokenLocal),
			Else,
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 3),
			RefCast({nullable: false, heap: Type(rootsType)}),
			LocalSet(rootsLocal)
		].concat(WasmBytesSupport.checkedStructRootIndex(offsetLocal, indexLocal,
			[LocalGet(rootsLocal), StructGet(rootsType, WasmGcTypePlan.arrayLengthFieldIndex())],
			trapInstructions(InvalidRootStorage)))
			.concat([
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({nullable: false, heap: Type(rootsStorageType)}),
				LocalGet(indexLocal),
				ArrayGet(rootsStorageType),
				LocalGet(valueLocal),
				RefEq,
				I32Eqz,
				If(null)
			])
			.concat(trapInstructions(InvalidRootStorage))
			.concat([End, I32Const(-2147483648), LocalGet(indexLocal), I32Or, LocalSet(tokenLocal), End]);
		return body.concat(managedByteSetI32(bytesLocal, offsetLocal, tokenLocal));
	}

	function structSetUtf8(bytesLocal:Int, offsetLocal:Int, textLocal:Int, nullableLocal:Int):Array<WasmInstruction> {
		var rootsType = plan.arrayType(ManagedBytes),
			rootsStorageType = plan.arrayStorageType(ManagedBytes),
			rootsLocal = representation.allocateLocal(representation.valueType(Array(ManagedBytes))),
			indexLocal = representation.allocateLocal(I32),
			utf8Local = representation.allocateLocal(representation.valueType(ManagedBytes)),
			tokenLocal = representation.allocateLocal(I32);
		var loadRootsData:Array<WasmInstruction> = [
			LocalGet(rootsLocal),
			StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
			RefCast({nullable: false, heap: Type(rootsStorageType)})
		];
		var body:Array<WasmInstruction> = [
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 3),
			RefCast({nullable: false, heap: Type(rootsType)}),
			LocalSet(rootsLocal)
		].concat(WasmBytesSupport.checkedStructRootIndex(offsetLocal, indexLocal,
			[LocalGet(rootsLocal), StructGet(rootsType, WasmGcTypePlan.arrayLengthFieldIndex())],
			trapInstructions(InvalidRootStorage)))
			.concat(loadRootsData)
			.concat([
				LocalGet(indexLocal),
				RefNull(Type(plan.managedBytesTypeIndex)),
				ArraySet(rootsStorageType),
				LocalGet(textLocal),
				RefIsNull,
				If(null),
				LocalGet(nullableLocal),
				I32Eqz,
				If(null)
			])
			.concat(trapInstructions(InvalidRootStorage))
			.concat([End, I32Const(0), LocalSet(tokenLocal), Else])
			.concat(managedBytesFromUtf8String(textLocal, utf8Local))
			.concat(loadRootsData)
			.concat([
				LocalGet(indexLocal),
				LocalGet(utf8Local),
				ArraySet(rootsStorageType),
				I32Const(-2147483648),
				LocalGet(indexLocal),
				I32Or,
				LocalSet(tokenLocal),
				End
			]);
		return body.concat(managedByteSetI32(bytesLocal, offsetLocal, tokenLocal));
	}

	/** Traps unless the index is in range; a length is never negative, so one unsigned compare also rejects a negative index. */
	function checkedIndex(indexLocal:Int, arrayLocal:Int, wrapperType:Int):Array<WasmInstruction>
		return [
			LocalGet(indexLocal),
			LocalGet(arrayLocal),
			StructGet(wrapperType, WasmGcTypePlan.arrayLengthFieldIndex()),
			I32LtU,
			I32Eqz,
			If(null)
		].concat(trapInstructions(IndexOutOfBounds)).concat([End]);

	/** Fails a runtime check with `failure` (`WasmGcContext.failure`). */
	function trapInstructions(failure:WasmRuntimeFailure):Array<WasmInstruction>
		return gc.failure(failure, representation.functionState().exceptionTag);

	inline function managedByteSlice(bytesLocal:Int, offsetLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(offsetLocal),
			I32Add
		];

	function bytesAlloc(lengthLocal:Int, destination:Int):Array<WasmInstruction>
		return [LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)]
			.concat(trapInstructions(NegativeByteLength))
			.concat([
				End,
				LocalGet(lengthLocal),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				I32Const(0),
				LocalGet(lengthLocal),
				RefNull(Any),
				StructNew(plan.managedBytesTypeIndex),
				LocalSet(destination)
			]);

	function bytesFromString(stringLocal:Int, destination:Int, nulTerminated:Bool = false):Array<WasmInstruction> {
		var length = representation.allocateLocal(I32),
			size = nulTerminated ? representation.allocateLocal(I32) : length,
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		var body:Array<WasmInstruction> = [
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 2),
			LocalSet(length)
		];
		if (nulTerminated)
			body = body.concat([LocalGet(length), I32Const(1), I32Add, LocalSet(size)]);
		body = body.concat([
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
			ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)
		]);
		if (nulTerminated)
			body = body.concat([LocalGet(storage), LocalGet(length), I32Const(0), ArraySet(plan.byteArrayTypeIndex)]);
		return body.concat([
			LocalGet(storage),
			I32Const(0),
			LocalGet(size),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(destination)
		]);
	}

	inline function managedBytesFromUtf8String(stringLocal:Int, destination:Int):Array<WasmInstruction>
		return bytesFromString(stringLocal, destination, true);

	function managedByteGet(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction>
		return checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 1)
			.concat(uncheckedByteGet(bytesLocal, indexLocal, destination));

	/** `managedByteGet` for an index already tested to be inside the bytes. */
	function uncheckedByteGet(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction>
		return managedByteSlice(bytesLocal, indexLocal)
			.concat([ArrayGetUnsigned(plan.byteArrayTypeIndex), LocalSet(destination)]);

	function managedByteSet(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction>
		return checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 1)
			.concat(uncheckedByteSet(bytesLocal, indexLocal, valueLocal));

	/** `managedByteSet` for an index already tested to be inside the bytes. */
	function uncheckedByteSet(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction>
		return managedByteSlice(bytesLocal, indexLocal)
			.concat([LocalGet(valueLocal), ArraySet(plan.byteArrayTypeIndex)]);

	function managedByteGetI32(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction> {
		var body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 4);
		for (byteIndex in 0...4) {
			body = body.concat(managedByteSlice(bytesLocal, indexLocal)).concat([
				I32Const(byteIndex),
				I32Add,
				ArrayGetUnsigned(plan.byteArrayTypeIndex)
			]);
			if (byteIndex > 0)
				body = body.concat([I32Const(byteIndex * 8), I32Shl, I32Or]);
		}
		body.push(LocalSet(destination));
		return body;
	}

	function managedByteSetI32(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var body = checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 4);
		for (byteIndex in 0...4) {
			body = body.concat(managedByteSlice(bytesLocal, indexLocal))
				.concat([I32Const(byteIndex), I32Add, LocalGet(valueLocal)]);
			if (byteIndex > 0)
				body = body.concat([I32Const(byteIndex * 8), I32ShrU]);
			body.push(ArraySet(plan.byteArrayTypeIndex));
		}
		return body;
	}

	function managedByteGetI64(bytesLocal:Int, indexLocal:Int, destination:Int):Array<WasmInstruction> {
		var low = representation.allocateLocal(I32),
			high = representation.allocateLocal(I32),
			highOffset = representation.allocateLocal(I32);
		return checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 8)
			.concat(managedByteGetI32(bytesLocal, indexLocal, low))
			.concat([LocalGet(indexLocal), I32Const(4), I32Add, LocalSet(highOffset)])
			.concat(managedByteGetI32(bytesLocal, highOffset, high))
			.concat([
				LocalGet(low),
				I64ExtendI32U,
				LocalGet(high),
				I64ExtendI32U,
				I64Const(32),
				I64Shl,
				I64Or,
				LocalSet(destination)
			]);
	}

	function managedByteSetI64(bytesLocal:Int, indexLocal:Int, valueLocal:Int):Array<WasmInstruction> {
		var low = representation.allocateLocal(I32),
			high = representation.allocateLocal(I32),
			highOffset = representation.allocateLocal(I32);
		return checkedByteIndex(plan.managedBytesTypeIndex, bytesLocal, indexLocal, 8)
			.concat([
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
			])
			.concat(managedByteSetI32(bytesLocal, indexLocal, low))
			.concat(managedByteSetI32(bytesLocal, highOffset, high));
	}

	function managedBytesView(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int,
			destination:Int):Array<WasmInstruction>
		return checkedByteRange(plan.managedBytesTypeIndex, bytesLocal, offsetLocal, lengthLocal)
			.concat(managedByteSlice(bytesLocal, offsetLocal))
			.concat([
				LocalGet(lengthLocal),
				RefNull(Any),
				StructNew(plan.managedBytesTypeIndex),
				LocalSet(destination)
			]);

	function managedBytesCopy(destinationLocal:Int, destinationOffsetLocal:Int, sourceLocal:Int,
			lengthLocal:Int):Array<WasmInstruction> {
		var sourceOffsetLocal = representation.allocateLocal(I32);
		return checkedByteRange(plan.managedBytesTypeIndex, destinationLocal, destinationOffsetLocal, lengthLocal)
			.concat([I32Const(0), LocalSet(sourceOffsetLocal)])
			.concat(checkedByteRange(plan.managedBytesTypeIndex, sourceLocal, sourceOffsetLocal, lengthLocal))
			.concat(managedByteSlice(destinationLocal, destinationOffsetLocal))
			.concat(managedByteSlice(sourceLocal, sourceOffsetLocal))
			.concat([LocalGet(lengthLocal), ArrayCopy(plan.byteArrayTypeIndex, plan.byteArrayTypeIndex)]);
	}

	function managedBytesCopyPointer(bytesLocal:Int, pointerOffsetLocal:Int, lengthOffsetLocal:Int,
			destination:Int):Array<WasmInstruction> {
		var pointer = representation.allocateLocal(I32),
			length = representation.allocateLocal(I32),
			storage = representation.allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)}));
		return managedByteGetI32(bytesLocal, pointerOffsetLocal, pointer)
			.concat(managedByteGetI32(bytesLocal, lengthOffsetLocal, length))
			.concat([LocalGet(length), I32Const(0), I32LtS, If(null)])
			.concat(trapInstructions(NegativeByteLength))
			.concat([End, LocalGet(length), ArrayNewDefault(plan.byteArrayTypeIndex), LocalSet(storage)])
			.concat(WasmGcBoundaryCopy.fromLinear(gc, [LocalGet(storage)], [I32Const(0)], [LocalGet(pointer)],
			[LocalGet(length)]))
			.concat([
				LocalGet(storage),
				I32Const(0),
				LocalGet(length),
				RefNull(Any),
				StructNew(plan.managedBytesTypeIndex),
				LocalSet(destination)
			]);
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
			StructNew(plan.bytesTypeIndex),
			LocalSet(destination)
		];
	}

	/** A string of `length` zero bytes. */
	function asciiString(lengthLocal:Int, destination:Int):Array<WasmInstruction>
		return [LocalGet(lengthLocal), I32Const(0), I32LtS, If(null)]
			.concat(trapInstructions(NegativeByteLength))
			.concat([
				End,
				LocalGet(lengthLocal),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				I32Const(0),
				LocalGet(lengthLocal),
				StructNew(plan.bytesTypeIndex),
				LocalSet(destination)
			]);

	inline function checkedByteRange(wrapperType:Int, bytesLocal:Int, offsetLocal:Int,
			lengthLocal:Int):Array<WasmInstruction>
		return WasmBytesSupport.checkedByteRange(offsetLocal, lengthLocal,
			[LocalGet(bytesLocal), StructGet(wrapperType, 2)], trapInstructions(BytesOutOfBounds));

	inline function byteIndexOutside(bytesLocal:Int, indexLocal:Int, width:Int):Array<WasmInstruction>
		return WasmBytesSupport.byteIndexOutside(indexLocal, width,
			[LocalGet(bytesLocal), StructGet(plan.managedBytesTypeIndex, 2)]);

	inline function byteRangeOutside(bytesLocal:Int, offsetLocal:Int, lengthLocal:Int):Array<WasmInstruction>
		return WasmBytesSupport.byteRangeOutside(offsetLocal, lengthLocal,
			[LocalGet(bytesLocal), StructGet(plan.managedBytesTypeIndex, 2)]);

	/** `body` when `width` bytes at `indexLocal` are inside the bytes, else `outside` into `destination`: Haxe's Bytes read 0 there. */
	function insideBytes(bytesLocal:Int, indexLocal:Int, width:Int, body:Array<WasmInstruction>,
			outside:WasmInstruction, destination:Int):Array<WasmInstruction>
		return byteIndexOutside(bytesLocal, indexLocal, width)
			.concat([If(null), outside, LocalSet(destination), Else])
			.concat(body)
			.concat([End]);

	inline function checkedByteIndex(wrapperType:Int, bytesLocal:Int, indexLocal:Int,
			width:Int):Array<WasmInstruction>
		return WasmBytesSupport.checkedByteIndex(indexLocal, width,
			[LocalGet(bytesLocal), StructGet(wrapperType, 2)], trapInstructions(BytesOutOfBounds));
}
