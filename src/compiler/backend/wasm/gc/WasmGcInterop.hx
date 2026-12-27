package compiler.backend.wasm.gc;

import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.backend.wasm.WasmRepresentation.WasmInteropRepresentation;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringKind;
import compiler.backend.wasm.WasmRepresentation.WasmLoweringResult;
import compiler.backend.wasm.runtime.WasmCAbi;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmLocal;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmTypes.WasmFunctionType;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.core.InternalError;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrCNativeArgumentMode;
import compiler.ir.Ir.IrType;
import compiler.ir.Ir.IrValue;

/** HXI and C-native ABI conversion for native Wasm GC values. */
class WasmGcInterop implements WasmInteropRepresentation {
	final gc:WasmGcContext;
	final plan:WasmGcTypePlan;
	final functionContext:Null<WasmGcFunctionContext>;
	final moduleInterop:WasmGcInterop;

	final scratchChunk:Int;
	final scratchTop:Int;
	final scratchAllocator:Int;
	final scratchRestorer:Int;
	final nativePointerReleaseIndices:Array<Int>;
	final nativePointerReleaseBySymbol:SymbolMap<Int>;

	/** `__haxeon_gc_relocate_roots`, on the module-level interop; -1 without a scratch bridge. */
	var rootRelocator = -1;

	/** `__haxeon_gc_restore_root_tokens`, created with rootRelocator. */
	var rootTokenRestorer = -1;

	public function new(gc:WasmGcContext, scratchChunk:Int, scratchTop:Int, scratchAllocator:Int,
			scratchRestorer:Int, pointerReleases:SymbolMap<Int>,
			?functionContext:WasmGcFunctionContext,
			?moduleInterop:WasmGcInterop) {
		this.gc = gc;
		this.plan = gc.plan;
		this.functionContext = functionContext;
		if (moduleInterop == null) {
			this.scratchChunk = scratchChunk;
			this.scratchTop = scratchTop;
			this.scratchAllocator = scratchAllocator;
			this.scratchRestorer = scratchRestorer;
			this.nativePointerReleaseBySymbol = pointerReleases.copy();
			this.nativePointerReleaseIndices =
				[for (symbol in pointerReleases.keys()) pointerReleases.get(symbol) ?? 0];
			this.nativePointerReleaseIndices.sort((left, right) -> left - right);
		} else {
			this.scratchChunk = -1;
			this.scratchTop = -1;
			this.scratchAllocator = -1;
			this.scratchRestorer = -1;
			this.nativePointerReleaseBySymbol = new SymbolMap();
			this.nativePointerReleaseIndices = [];
		}
		this.moduleInterop = moduleInterop == null ? this : moduleInterop;
	}

	public function forFunctionContext(context:WasmGcFunctionContext):WasmGcInterop
		return new WasmGcInterop(gc, -1, -1, -1, -1, new SymbolMap(), context, moduleInterop);

	function allocateLocal(type:WasmValueType):Int
		return functionState().allocateLocal(type);

	function functionState():WasmGcFunctionContext {
		if (functionContext == null)
			throw new InternalError("Wasm GC interop operation requires a function context");
		return functionContext;
	}

	static function isNativePointerType(type:IrType):Bool
		return switch type {
			case Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER): true;
			case _: false;
		};

	public function lowerRuntimeCall(name:String, output:IrValue, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>):WasmLoweringResult {
		if (name == "structGetUtf8") {
			if ((switch (output.type) {
				case Bytes: false;
				default: true;
			}) || arguments.length != 3 || (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			}) || (switch (arguments[2].type) {
				case Bool: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI UTF-8 field getter signature");
			var pointer = allocateLocal(I32);
			return Handled(managedByteGetI32(argumentLocals[0], argumentLocals[1],
				pointer).concat(copyNativeCStringResult(pointer, outputLocal)));
		}
		if (name == "structGetPointer") {
			if (!isNativePointerType(output.type) || arguments.length != 3 || (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[2].type) {
				case Bool: false;
				default: true;
			}) || argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI pointer-field getter signature");
			var pointer = allocateLocal(I32),
				body:Array<WasmInstruction> = managedByteGetI32(argumentLocals[0], argumentLocals[1], pointer);
			var instructions:Array<WasmInstruction> = body.concat(wrapNativePointer(pointer, -1, argumentLocals[2],
				true, outputLocal));
			return Handled(instructions);
		}
		// HXI callback entries receive records and pointers as linear-memory addresses from the host.
		if (name == "structFromLinear") {
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			}) || arguments.length != 2 || (switch (arguments[0].type) {
				case I32: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			}) || argumentLocals.length != 2)
				throw new InternalError("Invalid Wasm GC HXI linear record copy signature");
			var storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
				position = allocateLocal(I32),
				pointer = argumentLocals[0],
				size = argumentLocals[1];
			return Handled([
				LocalGet(size),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				I32Const(0),
				LocalSet(position),
				Block(null),
				Loop(null),
				LocalGet(position),
				LocalGet(size),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(storage),
				LocalGet(position),
				LocalGet(pointer),
				LocalGet(position),
				I32Add,
				I32Load8U(0),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Add,
				LocalSet(position),
				Br(0),
				End,
				End,
				LocalGet(storage),
				I32Const(0),
				LocalGet(size),
				RefNull(Any),
				StructNew(plan.managedBytesTypeIndex),
				LocalSet(outputLocal)
			]);
		}
		if (name == "structToLinear") {
			if ((switch (output.type) {
				case Void: false;
				default: true;
			}) || arguments.length != 3 || (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			}) || (switch (arguments[2].type) {
				case I32: false;
				default: true;
			})
				|| argumentLocals.length != 3)
				throw new InternalError("Invalid Wasm GC HXI linear record store signature");
			return Handled(requireGcBytesLength(argumentLocals[0],
				0).concat(copyGcBytesToLinear(argumentLocals[0], argumentLocals[1])));
		}
		// Wasm GC keeps a callback handle as its i32 table index too.
		if (name == "nativeCallbackFromIndex" || name == "nativeCallbackIndex" || name == "nativeCallbackPointer") {
			if (arguments.length != 1 || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC native callback handle signature");
			return Handled([LocalGet(argumentLocals[0]), LocalSet(outputLocal)]);
		}
		if (name == "nativePointerFromAddress") {
			if (!isNativePointerType(output.type) || arguments.length != 1 || (switch (arguments[0].type) {
				case I32: false;
				default: true;
			}) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC native pointer address signature");
			return Handled(wrapNativePointer(argumentLocals[0], -1, null, true, outputLocal));
		}
		if (name == "native_pointer_is_closed") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			}) || arguments.length != 1 || !isNativePointerType(arguments[0].type) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC native pointer status signature");
			var pointer = argumentLocals[0];
			return Handled([
				LocalGet(pointer),
				RefIsNull,
				If(I32),
				I32Const(1),
				Else,
				LocalGet(pointer),
				StructGet(plan.nativePointerTypeIndex, 2),
				End,
				LocalSet(outputLocal)
			]);
		}
		if (name == "native_pointer_close") {
			if ((switch (output.type) {
				case Bool: false;
				default: true;
			}) || arguments.length != 1 || !isNativePointerType(arguments[0].type) || argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC native pointer close signature");
			var pointer = argumentLocals[0],
				releaseFunction = allocateLocal(I32),
				body:Array<WasmInstruction> = [
					I32Const(0),
					LocalSet(outputLocal),
					LocalGet(pointer),
					RefIsNull,
					If(null)
				];
			body.push(Else);
			body = body.concat([LocalGet(pointer), StructGet(plan.nativePointerTypeIndex, 2), I32Eqz, If(null)]);
			body = body.concat([
				LocalGet(pointer),
				StructGet(plan.nativePointerTypeIndex, 1),
				LocalSet(releaseFunction)
			]);
			for (index in moduleInterop.nativePointerReleaseIndices) {
				body = body.concat([
					LocalGet(releaseFunction),
					I32Const(index),
					I32Eq,
					If(null),
					LocalGet(pointer),
					StructGet(plan.nativePointerTypeIndex, 0),
					Call(index),
					LocalGet(pointer),
					I32Const(0),
					StructSet(plan.nativePointerTypeIndex, 0),
					LocalGet(pointer),
					I32Const(1),
					StructSet(plan.nativePointerTypeIndex, 2),
					I32Const(1),
					LocalSet(outputLocal),
					End
				]);
			}
			body = body.concat([End, End]);
			return Handled(body);
		}
		if (name == "native_pointer_owned_from_slot") {
			if (!isNativePointerType(output.type) || arguments.length != 7 || (switch (arguments[0].type) {
				case ManagedBytes: false;
				default: true;
			}) || (switch (arguments[1].type) {
				case I32: false;
				default: true;
			})
				|| (switch (arguments[5].type) {
				case Bytes: false;
				default: true;
			}) || (switch (arguments[6].type) {
				case Bool: false;
				default: true;
			}) || argumentLocals.length != 7)
				throw new InternalError("Invalid Wasm GC owned pointer slot helper signature");
			var releaseSymbol = functionState().functionStringConstants.get(arguments[5].id);
			if (releaseSymbol == null)
				throw new InternalError("Wasm GC owned pointer slot release symbol must be a literal");
			var releaseId = SymbolTable.known(releaseSymbol),
				releaseFunction = releaseId.isNone() ? null : moduleInterop.nativePointerReleaseBySymbol.get(releaseId);
			if (releaseFunction == null)
				throw new InternalError('Wasm GC owned pointer slot has no imported release function "' + releaseSymbol
					+ '"');
			var pointer = allocateLocal(I32),
				body:Array<WasmInstruction> = managedByteGetI32(argumentLocals[0], argumentLocals[1], pointer);
			var instructions:Array<WasmInstruction> = body.concat(wrapNativePointer(pointer, releaseFunction,
				argumentLocals[6], true, outputLocal));
			return Handled(instructions);
		}
		if (name == "structStorage") {
			// The bytes object has a slot for roots (field 3), so a structure's storage is the bytes themselves.
			if ((switch (output.type) {
				case ManagedBytes: false;
				default: true;
			})
				|| arguments.length != 1
				|| argumentLocals.length != 1)
				throw new InternalError("Invalid Wasm GC HXI structure storage signature");
			return Handled([LocalGet(argumentLocals[0]), LocalSet(outputLocal)]);
		}
		if (name == "structSetRoots") {
			if (arguments.length != 2
				|| (switch (arguments[0].type) {
					case ManagedBytes: false;
					default: true;
				})
					|| !Type.enumEq(arguments[1].type, Array(ManagedBytes))
					|| argumentLocals.length != 2)
					throw new InternalError("Invalid Wasm GC HXI structure root attachment signature");
			return Handled([
				LocalGet(argumentLocals[0]),
				LocalGet(argumentLocals[1]),
				StructSet(plan.managedBytesTypeIndex, 3)
			]);
		}
		if (name == "structGetRoots") {
			if (!Type.enumEq(output.type, Array(ManagedBytes))
				|| arguments.length != 1
				|| (switch (arguments[0].type) {
					case ManagedBytes: false;
					default: true;
				})
					|| argumentLocals.length != 1)
					throw new InternalError("Invalid Wasm GC HXI structure root query signature");
			// Null when the structure holds none yet.
			var rootsType = plan.arrayType(ManagedBytes);
			return Handled([
				RefNull(Type(rootsType)),
				LocalSet(outputLocal),
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 3),
				RefTest({nullable: false, heap: Type(rootsType)}),
				If(null),
				LocalGet(argumentLocals[0]),
				StructGet(plan.managedBytesTypeIndex, 3),
				RefCast({nullable: false, heap: Type(rootsType)}),
				LocalSet(outputLocal),
				End
			]);
		}
		return UseDefault;
	}

	function nativePointerRaw(pointerLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(pointerLocal),
			RefIsNull,
			If(I32),
			I32Const(0),
			Else,
			LocalGet(pointerLocal),
			StructGet(plan.nativePointerTypeIndex, 0),
			End
		];

	function wrapNativePointer(rawLocal:Int, releaseFunction:Int, nullableLocal:Null<Int>, nullable:Bool,
			destination:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [LocalGet(rawLocal), I32Eqz, If(null)];
		if (nullableLocal != null)
			body = body.concat([LocalGet(nullableLocal), I32Eqz, If(null), Unreachable, End]);
		else if (!nullable)
			body.push(Unreachable);
		body = body.concat([
			RefNull(Type(plan.nativePointerTypeIndex)),
			LocalSet(destination),
			Else,
			LocalGet(rawLocal),
			I32Const(releaseFunction),
			I32Const(0),
			StructNew(plan.nativePointerTypeIndex),
			LocalSet(destination),
			End
		]);
		return body;
	}

	public function lowerCNativeCall(native:IrCNative, arguments:Array<IrValue>, outputLocal:Int,
			argumentLocals:Array<Int>, importIndex:Int,
			pointerLengthImportIndex:Int, pointerReleaseImportIndex:Int):WasmLoweringResult {
		var usesScratchBridge = false;
		for (index in 0...native.argumentModes.length)
			switch native.argumentModes[index] {
				case BytesInput(_) | BytesInputOutput(_) | BytesOutput(_) | BytesSize | Output | InputOutput
					| FixedInput(_, _, _) | FixedValue(_, _, _) | FixedOutput(_, _, _) | FixedInputOutput(_, _, _):
					usesScratchBridge = true;
				case Value if ((switch (arguments[index].type) {
					case Bytes: true;
					default: false;
				}) || (switch (arguments[index].type) {
					case ManagedBytes: true;
					default: false;
				})): usesScratchBridge = true;
				case Value:
			}
		var bytePointerResult = (switch (native.result) {
			case ManagedBytes: true;
			default: false;
		}) && native.pointerLength != null,
			byteStringResult = (switch (native.result) {
			case Bytes: true;
			default: false;
		});
		if (bytePointerResult && pointerLengthImportIndex < 0)
			throw new InternalError('Wasm GC C native "${native.name}" has no imported byte-result length function');
		if (bytePointerResult && native.pointerOwnership == "owned" && pointerReleaseImportIndex < 0)
			throw new InternalError('Wasm GC C native "${native.name}" has no imported byte-result release function');
		var fixedAggregateResult = native.fixedResult != null,
			abi = WasmCAbi.of(native);
		if (fixedAggregateResult)
			usesScratchBridge = true;
		if (usesScratchBridge && (moduleInterop.scratchAllocator < 0 || moduleInterop.scratchTop < 0))
			throw new InternalError('Wasm GC C native "${native.name}" requires a configured linear scratch bridge');
		var body:Array<WasmInstruction> = [],
			hostScratch = usesScratchBridge && moduleInterop.scratchChunk >= 0,
			savedChunk = hostScratch ? allocateLocal(I32) : -1,
			savedTop = usesScratchBridge ? allocateLocal(I32) : -1,
			bytePointers:Array<Null<Int>> = [];
		bytePointers.resize(arguments.length);
		if (usesScratchBridge) {
			if (hostScratch)
				body = body.concat([GlobalGet(moduleInterop.scratchChunk), LocalSet(savedChunk)]);
			body = body.concat([GlobalGet(moduleInterop.scratchTop), LocalSet(savedTop)]);
		}
		for (index in 0...arguments.length)
			switch native.argumentModes[index] {
				case BytesInput(_) | BytesInputOutput(_):
					if ((switch (arguments[index].type) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" byte input $index has type ${compiler.ir.IrTypeIdentity.text(arguments[index].type)}');
					var bytesLocal = argumentLocals[index],
						pointer = allocateLocal(I32);
					bytePointers[index] = pointer;
					body = body.concat([
						LocalGet(bytesLocal),
						StructGet(plan.managedBytesTypeIndex, 2),
						I32Const(8),
						Call(moduleInterop.scratchAllocator),
						LocalSet(pointer)
					]);
					body = body.concat(copyGcBytesToLinear(bytesLocal, pointer));
				case FixedInput(size, alignment, pointerFree) | FixedValue(size, alignment, pointerFree):
					if ((switch (arguments[index].type) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" fixed input $index must be a managed aggregate');
					var bytesLocal = argumentLocals[index],
						pointer = allocateLocal(I32);
					bytePointers[index] = pointer;
					var nullablePointer = switch native.argumentModes[index] {
						case FixedInput(_, _, _): true;
						case _: false;
					};
					// A C pointer may be absent; by-value aggregates still require their full layout.
					if (nullablePointer)
						body = body.concat([
							I32Const(0),
							LocalSet(pointer),
							LocalGet(bytesLocal),
							RefIsNull,
							I32Eqz,
							If(null)
						]);
					body = body.concat([
						LocalGet(bytesLocal),
						StructGet(plan.managedBytesTypeIndex, 2),
						I32Const(size),
						I32Eq,
						I32Eqz,
						If(null),
						Unreachable,
						End,
						I32Const(size),
						I32Const(alignment),
						Call(moduleInterop.scratchAllocator),
						LocalSet(pointer)
					]);
					body = body.concat(copyGcBytesToLinear(bytesLocal, pointer));
					if (!pointerFree)
						body = body.concat(relocateFixedInputPointerFields(bytesLocal, pointer, size));
					if (nullablePointer)
						body.push(End);
				case Output | InputOutput:
					if ((switch (arguments[index].type) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" scalar output pointer $index must use managed bytes');
					var bytesLocal = argumentLocals[index],
						pointer = allocateLocal(I32);
					bytePointers[index] = pointer;
					body = body.concat([
						LocalGet(bytesLocal),
						StructGet(plan.managedBytesTypeIndex, 2),
						I32Const(8),
						Call(moduleInterop.scratchAllocator),
						LocalSet(pointer)
					]);
					// HXI zeroes @out buffers and seeds @inout buffers before this call.
					body = body.concat(copyGcBytesToLinear(bytesLocal, pointer));
				case FixedOutput(size, alignment, pointerFree) | FixedInputOutput(size, alignment, pointerFree):
					if ((switch (arguments[index].type) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" aggregate output $index must use managed bytes');
					var bytesLocal = argumentLocals[index],
						pointer = allocateLocal(I32);
					bytePointers[index] = pointer;
					// A record C may write through can be absent, as one it only reads; HXI makes every output's.
					var absent = native.argumentModes[index].match(FixedInputOutput(_, _, _));
					if (absent)
						body = body.concat([
							I32Const(0),
							LocalSet(pointer),
							LocalGet(bytesLocal),
							RefIsNull,
							I32Eqz,
							If(null)
						]);
					body = body.concat([
						LocalGet(bytesLocal),
						StructGet(plan.managedBytesTypeIndex, 2),
						I32Const(size),
						I32Eq,
						I32Eqz,
						If(null),
						Unreachable,
						End,
						I32Const(size),
						I32Const(alignment),
						Call(moduleInterop.scratchAllocator),
						LocalSet(pointer)
					]);
					// HXI constructs zeroed @out aggregates and supplies the current @inout layout.
					body = body.concat(copyGcBytesToLinear(bytesLocal, pointer));
					if (!pointerFree)
						switch native.argumentModes[index] {
							case FixedInputOutput(_, _,
								_): body = body.concat(relocateFixedInputPointerFields(bytesLocal, pointer, size));
							case _:
								// A fixed output starts with zeroed pointer fields.
						}
					if (absent)
						body.push(End);
				case BytesOutput(sizeArgument):
					if ((switch (arguments[index].type) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" byte output $index has type ${compiler.ir.IrTypeIdentity.text(arguments[index].type)}');
					var bytesLocal = argumentLocals[index],
						sizeLocal = argumentLocals[sizeArgument],
						sizeOffset = allocateLocal(I32),
						capacity = allocateLocal(I32),
						pointer = allocateLocal(I32);
					bytePointers[index] = pointer;
					body = body.concat([
						LocalGet(bytesLocal),
						RefIsNull,
						If(null),
						I32Const(0),
						LocalSet(pointer),
						Else,
						I32Const(0),
						LocalSet(sizeOffset)
					]);
					body = body.concat(requireGcBytesLength(sizeLocal, 4));
					body = body.concat(managedByteGetI32(sizeLocal, sizeOffset, capacity));
					body = body.concat([
						LocalGet(capacity),
						LocalGet(bytesLocal),
						StructGet(plan.managedBytesTypeIndex, 2),
						I32Eq,
						I32Eqz,
						If(null),
						Unreachable,
						End,
						LocalGet(bytesLocal),
						StructGet(plan.managedBytesTypeIndex, 2),
						I32Const(8),
						Call(moduleInterop.scratchAllocator),
						LocalSet(pointer)
					]);
					body = body.concat(copyGcBytesToLinear(bytesLocal, pointer));
					body.push(End);
				case BytesSize:
					if ((switch (arguments[index].type) {
						case ManagedBytes: false;
						default: true;
					}))
						throw new InternalError('Wasm GC C native "${native.name}" byte size $index has type ${compiler.ir.IrTypeIdentity.text(arguments[index].type)}');
					var bytesLocal = argumentLocals[index],
						pointer = allocateLocal(I32);
					bytePointers[index] = pointer;
					body = body.concat(requireGcBytesLength(bytesLocal, 4));
					body = body.concat([
						LocalGet(bytesLocal),
						StructGet(plan.managedBytesTypeIndex, 2),
						I32Const(8),
						Call(moduleInterop.scratchAllocator),
						LocalSet(pointer)
					]);
					body = body.concat(copyGcBytesToLinear(bytesLocal, pointer));
				case Value:
					if ((switch (arguments[index].type) {
						case Bytes: true;
						default: false;
					})) {
						var stringLocal = argumentLocals[index],
							pointer = allocateLocal(I32),
							length = allocateLocal(I32);
						bytePointers[index] = pointer;
						body = body.concat([LocalGet(stringLocal), RefIsNull, If(I32), I32Const(0), Else]);
						body = body.concat([
							LocalGet(stringLocal),
							StructGet(plan.bytesTypeIndex, 2),
							LocalTee(length),
							I32Const(1),
							I32Add,
							I32Const(8),
							Call(moduleInterop.scratchAllocator),
							LocalTee(pointer)
						]);
						body = body.concat(copyGcStringToLinear(stringLocal, pointer, length));
						body = body.concat([End, LocalSet(pointer)]);
					} else if ((switch (arguments[index].type) {
						case ManagedBytes: true;
						default: false;
					})) {
						// Null bytes (an absent nullable pointer) pass NULL, as on wasm32 and HL.
						var bytesLocal = argumentLocals[index],
							pointer = allocateLocal(I32);
						bytePointers[index] = pointer;
						body = body.concat([
							I32Const(0),
							LocalSet(pointer),
							LocalGet(bytesLocal),
							RefIsNull,
							I32Eqz,
							If(null)
						]);
						body = body.concat([
							LocalGet(bytesLocal),
							StructGet(plan.managedBytesTypeIndex, 2),
							I32Const(8),
							Call(moduleInterop.scratchAllocator),
							LocalSet(pointer)
						]);
						body = body.concat(copyGcBytesToLinear(bytesLocal, pointer));
						// An array of records (HXI's `array()`) borrows like one record: its elements' pointer fields
						// hold tokens until relocation. Plain bytes have no roots, and the relocator returns at once.
						body = body.concat(relocateFixedInputPointerFields(bytesLocal, pointer, 0));
						body.push(End);
					} else if (isNativePointerType(arguments[index].type)) {
						var pointer = allocateLocal(I32);
						bytePointers[index] = pointer;
						body = body.concat(nativePointerRaw(argumentLocals[index]));
						body.push(LocalSet(pointer));
					} else
						bytePointers[index] = null;
				case _:
					throw new InternalError('Wasm GC C native "${native.name}" has an unsupported argument direction');
			}
		// A record result lands in scratch storage: the C function writes it through a leading result pointer, or
		// returns its single scalar, which is stored there.
		var resultRecord = fixedAggregateResult ? allocateLocal(I32) : -1;
		if (native.fixedResult != null) {
			var layout = native.fixedResult;
			if (layout == null)
				throw new InternalError('Wasm GC C native "${native.name}" has no record result layout');
			// The pointer is either the leading argument or the address the scalar is stored to after the call.
			body = body.concat([
				I32Const(layout.size),
				I32Const(layout.alignment),
				Call(moduleInterop.scratchAllocator),
				LocalTee(resultRecord)
			]);
		}
		for (index in 0...arguments.length) {
			var pointer = bytePointers[index];
			body.push(LocalGet(pointer == null ? argumentLocals[index] : pointer));
			body = body.concat(abi.lowerArgument(index));
		}
		var nativePointerResult = isNativePointerType(native.result),
			resultLocal = (switch (native.result) {
				case Void: true;
				default: false;
			}) ? -1 : fixedAggregateResult ? resultRecord : allocateLocal((bytePointerResult
				|| byteStringResult
				|| nativePointerResult) ? I32 : plan.valueType(native.result));
		body.push(Call(importIndex));
		if (fixedAggregateResult) {
			if (abi.directResult != null)
				body.push(abi.directResult.store);
		} else {
			body = body.concat(abi.raiseResult());
			if (resultLocal >= 0)
				body.push(LocalSet(resultLocal));
		}
		for (index in 0...arguments.length)
			switch native.argumentModes[index] {
				case BytesInputOutput(_) | BytesSize:
					var pointer = bytePointers[index];
					if (pointer == null)
						throw new InternalError('Wasm GC C native "${native.name}" byte argument $index has no scratch pointer');
					body = body.concat(copyLinearToGcBytes(argumentLocals[index], pointer));
				case Output | InputOutput:
					var pointer = bytePointers[index];
					if (pointer == null)
						throw new InternalError('Wasm GC C native "${native.name}" scalar output pointer $index has no scratch pointer');
					body = body.concat(copyLinearToGcBytes(argumentLocals[index], pointer));
				case FixedOutput(_, _, _) | FixedInputOutput(_, _, _):
					var pointer = bytePointers[index];
					if (pointer == null)
						throw new InternalError('Wasm GC C native "${native.name}" aggregate argument $index has no scratch pointer');
					var absent = native.argumentModes[index].match(FixedInputOutput(_, _, _));
					if (absent)
						body = body.concat([LocalGet(pointer), If(null)]);
					var restoresTokens = switch native.argumentModes[index] {
						case FixedInputOutput(_, _, false): moduleInterop.rootTokenRestorer >= 0;
						default: false;
					};
					if (restoresTokens)
						body = body.concat([
							LocalGet(argumentLocals[index]),
							LocalGet(pointer),
							Call(moduleInterop.rootTokenRestorer)
						]);
					body = body.concat(copyLinearToGcBytes(argumentLocals[index], pointer));
					if (absent)
						body.push(End);
				case BytesOutput(_):
					var pointer = bytePointers[index];
					if (pointer == null)
						throw new InternalError('Wasm GC C native "${native.name}" byte output $index has no scratch pointer');
					body = body.concat([LocalGet(argumentLocals[index]), RefIsNull, If(null), Else]);
					body = body.concat(copyLinearToGcBytes(argumentLocals[index], pointer));
					body.push(End);
				case _:
			}
		if (bytePointerResult)
			body = body.concat(copyNativeBytesResult(native, argumentLocals, resultLocal, outputLocal,
				pointerLengthImportIndex, pointerReleaseImportIndex));
		else if (fixedAggregateResult)
			body = body.concat(copyNativeFixedResult(native, resultLocal, outputLocal));
		else if (byteStringResult)
			body = body.concat(copyNativeCStringResult(resultLocal, outputLocal));
		else if (nativePointerResult)
			body = body.concat(wrapNativePointer(resultLocal,
				native.pointerOwnership == "owned" ? pointerReleaseImportIndex : -1, null,
				native.pointerNullable, outputLocal));
		else if (resultLocal >= 0)
			body = body.concat([LocalGet(resultLocal), LocalSet(outputLocal)]);
		// Restore/free scratch memory AFTER copying any scratch-backed fixed aggregate result back to GC storage.
		if (usesScratchBridge) {
			if (hostScratch)
				body = body.concat([
					LocalGet(savedChunk),
					LocalGet(savedTop),
					Call(moduleInterop.scratchRestorer)
				]);
			else
				body = body.concat([LocalGet(savedTop), GlobalSet(moduleInterop.scratchTop)]);
		}
		return Handled(body);
	}

	function copyNativeFixedResult(native:IrCNative, pointer:Int, outputLocal:Int):Array<WasmInstruction> {
		var layout = native.fixedResult;
		if (layout == null)
			throw new InternalError('Wasm GC C native "${native.name}" has no fixed result layout');
		var storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			position = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(pointer),
				I32Eqz,
				If(null),
				Unreachable,
				End,
				LocalGet(pointer),
				I32Const(layout.alignment - 1),
				I32And,
				I32Eqz,
				I32Eqz,
				If(null),
				Unreachable,
				End,
				I32Const(layout.size),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				I32Const(0),
				LocalSet(position),
				Block(null),
				Loop(null),
				LocalGet(position),
				I32Const(layout.size),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(storage),
				LocalGet(position),
				LocalGet(pointer),
				LocalGet(position),
				I32Add,
				I32Load8U(0),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Add,
				LocalSet(position),
				Br(0),
				End,
				End,
				LocalGet(storage),
				I32Const(0),
				I32Const(layout.size),
				RefNull(Any),
				StructNew(plan.managedBytesTypeIndex),
				LocalSet(outputLocal)
			];
		return body;
	}

	function copyNativeBytesResult(native:IrCNative, argumentLocals:Array<Int>, pointer:Int, outputLocal:Int,
			lengthImportIndex:Int,
			releaseImportIndex:Int):Array<WasmInstruction> {
		var length = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			position = allocateLocal(I32),
			body:Array<WasmInstruction> = [LocalGet(pointer), I32Eqz, If(null)];
		if (native.pointerNullable)
			body = body.concat([RefNull(Type(plan.managedBytesTypeIndex)), LocalSet(outputLocal)]);
		else
			body.push(Unreachable);
		body.push(Else);
		for (argumentLocal in argumentLocals)
			body.push(LocalGet(argumentLocal));
		body = body.concat([
			Call(lengthImportIndex),
			LocalSet(length),
			LocalGet(length),
			I32Const(0),
			I32LtS,
			If(null),
			Unreachable,
			End,
			LocalGet(length),
			ArrayNewDefault(plan.byteArrayTypeIndex),
			LocalSet(storage),
			I32Const(0),
			LocalSet(position),
			Block(null),
			Loop(null),
			LocalGet(position),
			LocalGet(length),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(storage),
			LocalGet(position),
			LocalGet(pointer),
			LocalGet(position),
			I32Add,
			I32Load8U(0),
			ArraySet(plan.byteArrayTypeIndex),
			LocalGet(position),
			I32Const(1),
			I32Add,
			LocalSet(position),
			Br(0),
			End,
			End,
			LocalGet(storage),
			I32Const(0),
			LocalGet(length),
			RefNull(Any),
			StructNew(plan.managedBytesTypeIndex),
			LocalSet(outputLocal)
		]);
		if (native.pointerOwnership == "owned")
			body = body.concat([LocalGet(pointer), Call(releaseImportIndex)]);
		body.push(End);
		return body;
	}

	function copyNativeCStringResult(pointer:Int, outputLocal:Int):Array<WasmInstruction> {
		var length = allocateLocal(I32),
			storage = allocateLocal(Ref({nullable: false, heap: Type(plan.byteArrayTypeIndex)})),
			position = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(pointer),
				I32Eqz,
				If(null),
				RefNull(Type(plan.bytesTypeIndex)),
				LocalSet(outputLocal),
				Else,
				I32Const(0),
				LocalSet(length),
				Block(null),
				Loop(null),
				LocalGet(pointer),
				LocalGet(length),
				I32Add,
				I32Load8U(0),
				I32Eqz,
				BrIf(1),
				LocalGet(length),
				I32Const(1),
				I32Add,
				LocalSet(length),
				Br(0),
				End,
				End,
				LocalGet(length),
				ArrayNewDefault(plan.byteArrayTypeIndex),
				LocalSet(storage),
				I32Const(0),
				LocalSet(position),
				Block(null),
				Loop(null),
				LocalGet(position),
				LocalGet(length),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(storage),
				LocalGet(position),
				LocalGet(pointer),
				LocalGet(position),
				I32Add,
				I32Load8U(0),
				ArraySet(plan.byteArrayTypeIndex),
				LocalGet(position),
				I32Const(1),
				I32Add,
				LocalSet(position),
				Br(0),
				End,
				End
			];
		var units = allocateLocal(I32);
		return body.concat(compiler.backend.wasm.runtime.WasmUtf16Strings.count([LocalGet(length)],
			index -> [LocalGet(storage), LocalGet(index), ArrayGetUnsigned(plan.byteArrayTypeIndex)],
			() -> allocateLocal(I32), units))
			.concat([
				LocalGet(storage),
				I32Const(0),
				LocalGet(length),
				LocalGet(units),
				StructNew(plan.bytesTypeIndex),
				LocalSet(outputLocal),
				End
			]);
	}

	function copyGcBytesToLinear(bytesLocal:Int, pointer:Int):Array<WasmInstruction> {
		var position = allocateLocal(I32);
		return [
			I32Const(0),
			LocalSet(position),
			Block(null),
			Loop(null),
			LocalGet(position),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(pointer),
			LocalGet(position),
			I32Add,
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(position),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I32Store8(0),
			LocalGet(position),
			I32Const(1),
			I32Add,
			LocalSet(position),
			Br(0),
			End,
			End
		];
	}

	function copyGcStringToLinear(stringLocal:Int, pointer:Int, length:Int):Array<WasmInstruction> {
		var position = allocateLocal(I32);
		return [
			I32Const(0),
			LocalSet(position),
			Block(null),
			Loop(null),
			LocalGet(position),
			LocalGet(length),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(pointer),
			LocalGet(position),
			I32Add,
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 0),
			LocalGet(stringLocal),
			StructGet(plan.bytesTypeIndex, 1),
			LocalGet(position),
			I32Add,
			ArrayGetUnsigned(plan.byteArrayTypeIndex),
			I32Store8(0),
			LocalGet(position),
			I32Const(1),
			I32Add,
			LocalSet(position),
			Br(0),
			End,
			End,
			LocalGet(pointer),
			LocalGet(length),
			I32Add,
			I32Const(0),
			I32Store8(0)
		];
	}

	/** Gives C real addresses for a record copied to linear memory at `aggregatePointer` (see addRootRelocator). */
	function relocateFixedInputPointerFields(bytesLocal:Int, aggregatePointer:Int,
			aggregateSize:Int):Array<WasmInstruction> {
		// Without a relocator the program has no record roots, so no field holds a token.
		if (moduleInterop.rootRelocator < 0)
			return [];
		return [
			LocalGet(bytesLocal),
			LocalGet(aggregatePointer),
			Call(moduleInterop.rootRelocator)
		];
	}

	/**
	 * Adds `__haxeon_gc_relocate_roots(record, address)`. A GC record cannot hold linear addresses for the bytes its
	 * pointer fields borrow, so such a field holds a token (bit 31, plus bit 30 for a UTF-8 string that needs a NUL)
	 * and the bytes sit in the record's root slot for that field: slot `n` backs the pointer at byte `(n - 1) * 4`.
	 * Once the record is copied to `address`, this copies each rooted value to scratch memory, writes its address
	 * over the token, and recurses, since a rooted array of records has pointer fields of its own. Records built
	 * by `array()` keep each element's token at the element's own slot, so the slot comes from the field position.
	 */
	public function addRootRelocator(module:WasmModule):Void {
		var name = "__haxeon_gc_relocate_roots",
			type:WasmFunctionType = {
				parameters: [plan.valueType(ManagedBytes), I32],
				results: []
			},
			index = module.addFunction(new WasmFunction(name, type)),
			locals:Array<WasmLocal> = [],
			nextLocal = 2;
		rootRelocator = index;
		gc.functions.set(name, index);
		var lowering = new WasmGcInterop(gc, scratchChunk, scratchTop, scratchAllocator, scratchRestorer,
			new SymbolMap(),
			new WasmGcFunctionContext(gc, null, null, valueType -> {
				locals.push({type: valueType});
				return nextLocal++;
			}), this);
		module.setFunction(index, new WasmFunction(name, type, locals, lowering.rootRelocatorBody(0, 1, index)));
		// Copying an in/out record back must not replace its tokens with the scratch addresses C was given.
		var restoreName = "__haxeon_gc_restore_root_tokens",
			restoreLocals:Array<WasmLocal> = [],
			restoreNext = 2;
		rootTokenRestorer = module.addFunction(new WasmFunction(restoreName, type));
		gc.functions.set(restoreName, rootTokenRestorer);
		var restoring = new WasmGcInterop(gc, scratchChunk, scratchTop, scratchAllocator, scratchRestorer,
			new SymbolMap(),
			new WasmGcFunctionContext(gc, null, null, valueType -> {
				restoreLocals.push({type: valueType});
				return restoreNext++;
			}), this);
		module.setFunction(rootTokenRestorer,
			new WasmFunction(restoreName, type, restoreLocals, restoring.restoreRootTokensBody(0, 1)));
	}

	/** Writes each rooted field's token from the record over the address relocation gave C at `aggregatePointer`. */
	function restoreRootTokensBody(bytesLocal:Int, aggregatePointer:Int):Array<WasmInstruction> {
		var rootsType = plan.arrayType(ManagedBytes),
			rootsStorageType = plan.arrayStorageType(ManagedBytes),
			rootsLocal = allocateLocal(plan.valueType(Array(ManagedBytes))),
			rootIndexLocal = allocateLocal(I32),
			offsetLocal = allocateLocal(I32),
			tokenLocal = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 3),
				RefTest({
					nullable: false,
					heap: Type(rootsType)
				}),
				I32Eqz,
				If(null),
				Return,
				End,
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 3),
				RefCast({nullable: false, heap: Type(rootsType)}),
				LocalSet(rootsLocal),
				I32Const(1),
				LocalSet(rootIndexLocal),
				Block(null),
				Loop(null),
				LocalGet(rootIndexLocal),
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayLengthFieldIndex()),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(rootsStorageType)
				}),
				LocalGet(rootIndexLocal),
				ArrayGet(rootsStorageType),
				RefIsNull,
				I32Eqz,
				If(null),
				LocalGet(rootIndexLocal),
				I32Const(1),
				I32Sub,
				I32Const(2),
				I32Shl,
				LocalSet(offsetLocal)
			];
		body = body.concat(managedByteGetI32(bytesLocal, offsetLocal, tokenLocal));
		body = body.concat([
			LocalGet(aggregatePointer),
			LocalGet(offsetLocal),
			I32Add,
			LocalGet(tokenLocal),
			I32Store(0),
			End,
			LocalGet(rootIndexLocal),
			I32Const(1),
			I32Add,
			LocalSet(rootIndexLocal),
			Br(0),
			End,
			End
		]);
		return body;
	}

	function rootRelocatorBody(bytesLocal:Int, aggregatePointer:Int, self:Int):Array<WasmInstruction> {
		var rootsType = plan.arrayType(ManagedBytes),
			rootsStorageType = plan.arrayStorageType(ManagedBytes),
			rootsLocal = allocateLocal(plan.valueType(Array(ManagedBytes))),
			rootIndexLocal = allocateLocal(I32),
			rootValueLocal = allocateLocal(plan.valueType(ManagedBytes)),
			sourceLocal = allocateLocal(Ref({
				nullable: false,
				heap: Type(plan.managedBytesTypeIndex)
			})),
			tokenLocal = allocateLocal(I32),
			offsetLocal = allocateLocal(I32),
			targetLocal = allocateLocal(I32),
			body:Array<WasmInstruction> = [
				// Plain bytes (a UTF-8 copy or a scalar array) borrow nothing.
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 3),
				RefTest({nullable: false, heap: Type(rootsType)}),
				I32Eqz,
				If(null),
				Return,
				End,
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 3),
				RefCast({nullable: false, heap: Type(rootsType)}),
				LocalSet(rootsLocal),
				I32Const(1),
				LocalSet(rootIndexLocal),
				Block(null),
				Loop(null),
				LocalGet(rootIndexLocal),
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayLengthFieldIndex()),
				I32LtS,
				I32Eqz,
				BrIf(1),
				LocalGet(rootsLocal),
				StructGet(rootsType, WasmGcTypePlan.arrayDataFieldIndex()),
				RefCast({
					nullable: false,
					heap: Type(rootsStorageType)
				}),
				LocalGet(rootIndexLocal),
				ArrayGet(rootsStorageType),
				LocalTee(rootValueLocal),
				RefIsNull,
				I32Eqz,
				If(null),
				LocalGet(rootIndexLocal),
				I32Const(1),
				I32Sub,
				I32Const(2),
				I32Shl,
				LocalSet(offsetLocal),
				LocalGet(bytesLocal),
				StructGet(plan.managedBytesTypeIndex, 2),
				LocalGet(offsetLocal),
				I32Const(4),
				I32Add,
				I32LtS,
				If(null),
				Unreachable,
				End,
				LocalGet(rootValueLocal),
				RefCast({
					nullable: false,
					heap: Type(plan.managedBytesTypeIndex)
				}),
				LocalSet(sourceLocal),
				LocalGet(aggregatePointer),
				LocalGet(offsetLocal),
				I32Add,
				I32Load(0),
				LocalTee(tokenLocal),
				I32Const(-2147483648),
				I32And,
				I32Eqz,
				If(null),
				Unreachable,
				End,
				LocalGet(sourceLocal),
				StructGet(plan.managedBytesTypeIndex, 2),
				LocalGet(tokenLocal),
				I32Const(0x40000000),
				I32And,
				I32Eqz,
				I32Eqz,
				I32Add,
				I32Const(8),
				Call(moduleInterop.scratchAllocator),
				LocalSet(targetLocal)
			];
		body = body.concat(copyGcBytesToLinear(sourceLocal, targetLocal));
		body = body.concat([
			LocalGet(tokenLocal),
			I32Const(0x40000000),
			I32And,
			If(null),
			LocalGet(targetLocal),
			LocalGet(sourceLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			I32Add,
			I32Const(0),
			I32Store8(0),
			End,
			LocalGet(aggregatePointer),
			LocalGet(offsetLocal),
			I32Add,
			LocalGet(targetLocal),
			I32Store(0),
			LocalGet(sourceLocal),
			LocalGet(targetLocal),
			Call(self),
			End,
			LocalGet(rootIndexLocal),
			I32Const(1),
			I32Add,
			LocalSet(rootIndexLocal),
			Br(0),
			End,
			End
		]);
		return body;
	}

	function copyLinearToGcBytes(bytesLocal:Int, pointer:Int):Array<WasmInstruction> {
		var position = allocateLocal(I32);
		return [
			I32Const(0),
			LocalSet(position),
			Block(null),
			Loop(null),
			LocalGet(position),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			I32LtS,
			I32Eqz,
			BrIf(1),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 0),
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 1),
			LocalGet(position),
			I32Add,
			LocalGet(pointer),
			LocalGet(position),
			I32Add,
			I32Load8U(0),
			ArraySet(plan.byteArrayTypeIndex),
			LocalGet(position),
			I32Const(1),
			I32Add,
			LocalSet(position),
			Br(0),
			End,
			End
		];
	}

	function requireGcBytesLength(bytesLocal:Int, minimum:Int):Array<WasmInstruction>
		return [
			LocalGet(bytesLocal),
			StructGet(plan.managedBytesTypeIndex, 2),
			I32Const(minimum),
			I32LtS,
			If(null),
			Unreachable,
			End
		];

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

	/** Fails a runtime check with `failure` (`WasmGcContext.failure`). */
	function trapInstructions(failure:WasmRuntimeFailure):Array<WasmInstruction>
		return gc.failure(failure, functionState().exceptionTag);
}
