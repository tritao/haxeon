package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.lower.WasmFunctionBuilder;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.ir.Ir;
import compiler.ir.passes.values.IrValueLaneRuntime;

/** Physical storage primitives used by the portable lane policy on Wasm32. */
@:nullSafety(Strict)
class WasmLinearLaneStorage {
	public static function register(context:WasmLinearContext):Void {
		var allocator = -1, failure = WasmLinearFailure.of(context);
		for (native in context.program.natives) {
			var operation = IrValueLaneRuntime.storageOperation(native);
			if (operation == null)
				continue;
			if (allocator < 0) {
				var alloc:IrNative = {
					name: "$lane-storage:allocate",
					library: "haxeon_runtime",
					symbol: "__value_array_alloc",
					arguments: [I32, TypeRef, I32, I32, I32, Bool],
					result: Array(Dyn)
				};
				allocator = context.module.addFunction(WasmLinearValueArrays.allocate(context.module, alloc,
					context.allocatorFunction, failure));
			}
			var fn = switch operation {
				case IrLaneStorageOperation.ReplaceCapacity: WasmLinearValueArrays.replaceCapacity(native,
					context.allocatorFunction, failure);
				case IrLaneStorageOperation.NewLike: WasmLinearValueArrays.newLike(allocator, native.name);
				default: build(native, operation, failure);
			};
			var prefix:Array<WasmInstruction> = [];
			for (i in 0...native.arguments.length) switch native.arguments[i] {
				case Array(_): prefix = prefix.concat(WasmLinearValueArrays.resolveForward(i)).concat(requireArray(i,
					fn.type,
					failure));
				default:
			}
			for (i in 0...prefix.length) fn.body.insert(i, prefix[i]);
			context.functions.set(native.name, context.module.addFunction(fn));
		}
	}

	/**
	 * Checks that argument `index` is a value array, as code that starts a function of `type`: a failure that returns, in a
	 * runtime-neutral module, returns that function's results.
	 */
	static function requireArray(index:Int, type:WasmFunctionType, failure:WasmLinearFailure):Array<WasmInstruction> {
		var b = new WasmFunctionBuilder("require-lane", type);
		b.emitAll([LocalGet(index), I32Eqz, If(null)]);
		failure.emit(b, NullAccess);
		b.emitAll([
			End,
			LocalGet(index),
			I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
			I32Const(WasmLayout.VALUE_ARRAY_MARKER),
			I32Eq,
			I32Eqz,
			If(null)
		]);
		failure.emit(b, NotValueArray);
		b.emit(End);
		return b.body;
	}

	static function build(native:IrNative, operation:IrLaneStorageOperation, failure:WasmLinearFailure):WasmFunction {
		var b = new WasmFunctionBuilder(native.name, {
			parameters: [for (a in native.arguments) WasmModuleSupport.requireValueType(a)],
			results: WasmModuleSupport.resultTypes(native.result)
		});
		switch operation {
			case IrLaneStorageOperation.Length, IrLaneStorageOperation.Capacity, IrLaneStorageOperation.HasValidity:
				b.emitAll([
					LocalGet(0),
					I32Load(operation == IrLaneStorageOperation.Length ? WasmLayout.ARRAY_LENGTH_OFFSET
						: operation == IrLaneStorageOperation.Capacity ? WasmLayout.ARRAY_CAPACITY_OFFSET
						: WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET)
				]);
			case IrLaneStorageOperation.PublishLength:
				b.emitAll([LocalGet(0), LocalGet(1), I32Store(WasmLayout.ARRAY_LENGTH_OFFSET)]);
				b.emitAll(WasmLinearValueArrays.syncForwardLength());
			case IrLaneStorageOperation.Compatible:
				b.emit(I32Const(1));
				for (offset in [
					WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET,
					WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET,
					WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET,
					WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET
				])
					b.emitAll([LocalGet(0), I32Load(offset), LocalGet(1), I32Load(offset), I32Eq, I32And]);
			case IrLaneStorageOperation.Fail:
				for (code in 0...WasmRuntimeFailure.LANE_FAILURES.length) {
					b.emitAll([LocalGet(0), I32Const(code), I32Eq, If(null)]);
					failure.emit(b, WasmRuntimeFailure.LANE_FAILURES[code]);
					b.emit(End);
				}
				failure.emit(b, InvalidLaneFailure);
			case IrLaneStorageOperation.ClearScalars, IrLaneStorageOperation.ClearReferences,
				IrLaneStorageOperation.CopyScalars, IrLaneStorageOperation.CopyReferences:
				var scalar = operation == IrLaneStorageOperation.ClearScalars
					|| operation == IrLaneStorageOperation.CopyScalars,
					copy = operation == IrLaneStorageOperation.CopyScalars
						|| operation == IrLaneStorageOperation.CopyReferences,
					data = scalar ? WasmLayout.ARRAY_DATA_POINTER_OFFSET : WasmLayout.VALUE_ARRAY_REFERENCE_DATA_OFFSET,
					stride = b.local("stride-bytes", I32);
				b.emitAll([
					LocalGet(0),
					I32Load(scalar
						? WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET : WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET),
					I32Const(scalar ? 8 : 4),
					scalar ? I32DivS : I32Mul,
					LocalSet(stride),
					LocalGet(0),
					I32Load(data),
					LocalGet(1),
					LocalGet(stride),
					I32Mul,
					I32Add
				]);
				if (copy) b.emitAll([LocalGet(2), I32Load(data), LocalGet(3), LocalGet(stride), I32Mul, I32Add]);
				else b.emit(I32Const(0));
				b.emitAll([LocalGet(copy ? 4 : 2), LocalGet(stride), I32Mul, copy ? MemoryCopy : MemoryFill]);
			case IrLaneStorageOperation.ReadValidity:
				b.emitAll([LocalGet(0), I32Load(WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET), If(I32)]);
				WasmLinearValueArrays.appendValidityAddress(b);
				b.emitAll([
					I32Load8U(0),
					LocalGet(1),
					I32Const(7),
					I32And,
					I32ShrU,
					I32Const(1),
					I32And,
					Else,
					I32Const(1),
					End
				]);
			case IrLaneStorageOperation.WriteValidity:
				var address = b.local("address", I32), mask = b.local("mask", I32);
				b.emitAll([LocalGet(0), I32Load(WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET), If(null)]);
				WasmLinearValueArrays.appendValidityAddress(b);
				b.emit(LocalSet(address));
				b.emitAll([
					I32Const(1),
					LocalGet(1),
					I32Const(7),
					I32And,
					I32Shl,
					LocalSet(mask),
					LocalGet(address),
					LocalGet(address),
					I32Load8U(0),
					LocalGet(mask),
					I32Const(-1),
					I32Xor,
					I32And,
					LocalGet(2),
					If(I32),
					LocalGet(mask),
					Else,
					I32Const(0),
					End,
					I32Or,
					I32Store8(0),
					End
				]);
			case IrLaneStorageOperation.SwapScalars, IrLaneStorageOperation.SwapReferences:
				var scalar = operation == IrLaneStorageOperation.SwapScalars,
					data = scalar ? WasmLayout.ARRAY_DATA_POINTER_OFFSET : WasmLayout.VALUE_ARRAY_REFERENCE_DATA_OFFSET,
					stride = b.local("stride", I32),
					cursor = b.local("cursor", I32),
					left = b.local("left", I32),
					right = b.local("right", I32),
					temp = b.local("temporary", I32);
				b.emitAll([
					LocalGet(0),
					I32Load(scalar
						? WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET : WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET),
					I32Const(scalar ? 8 : 4),
					scalar ? I32DivS : I32Mul,
					LocalSet(stride),
					LocalGet(0),
					I32Load(data),
					LocalGet(1),
					LocalGet(stride),
					I32Mul,
					I32Add,
					LocalSet(left),
					LocalGet(0),
					I32Load(data),
					LocalGet(2),
					LocalGet(stride),
					I32Mul,
					I32Add,
					LocalSet(right),
					Block(null),
					Loop(null),
					LocalGet(cursor),
					LocalGet(stride),
					I32Eq,
					BrIf(1),
					LocalGet(left),
					LocalGet(cursor),
					I32Add,
					scalar ? I32Load8U(0) : I32Load(0),
					LocalSet(temp),
					LocalGet(left),
					LocalGet(cursor),
					I32Add,
					LocalGet(right),
					LocalGet(cursor),
					I32Add,
					scalar ? I32Load8U(0) : I32Load(0),
					scalar ? I32Store8(0) : I32Store(0),
					LocalGet(right),
					LocalGet(cursor),
					I32Add,
					LocalGet(temp),
					scalar ? I32Store8(0) : I32Store(0),
					LocalGet(cursor),
					I32Const(scalar ? 1 : 4),
					I32Add,
					LocalSet(cursor),
					Br(0),
					End,
					End
				]);
			case IrLaneStorageOperation.ReplaceCapacity, IrLaneStorageOperation.NewLike:
				throw new InternalError('The Wasm32 lane storage primitive ${IrValueLaneRuntime.storageText(operation)} has its own builder');
		}
		b.emit(Return);
		return b.finish();
	}
}
