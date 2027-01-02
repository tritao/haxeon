package compiler.backend.wasm.linear;

import compiler.backend.wasm.WasmArraySemantics;
import compiler.backend.wasm.WasmLayout;
import compiler.backend.wasm.WasmModule.WasmFunction;
import compiler.backend.wasm.WasmModule.WasmModule;
import compiler.backend.wasm.WasmModuleSupport;
import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.lower.WasmFunctionBuilder.WasmFunctionBuilder;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.ir.Ir.IrNative;

/** Byte-addressed scalar and reference access for Wasm32 inline arrays. */
class WasmLinearValueArrays {
	static inline final MAX_LINEAR_BYTES = 0x7ffffff0;

	public static function register(context:WasmLinearContext, used:Map<String, Bool>):Void {
		WasmLinearLaneStorage.register(context);
		var retypeAllocator = -1, failure = WasmLinearFailure.of(context);
		for (native in context.program.natives) if (used.exists(native.name)
			&& native.symbol == "__value_array_retype") {
			var alloc = WasmArraySemantics.valueArrayAllocNative("$linear-value-array:retype-allocate");
			retypeAllocator = context.module.addFunction(allocate(context.module, alloc, context.allocatorFunction,
				failure));
			break;
		}
		for (native in context.program.natives) if (used.exists(native.name) && supports(native.symbol)) {
			if (compiler.backend.wasm.runtime.WasmValueLaneRuntime.bind(context.functions, native)) continue;
			var fn = native.symbol == "__value_array_retype" ? retype(context.module, native, retypeAllocator,
				failure) : build(context.module, native, failure, context.allocatorFunction);
			if (WasmArraySemantics.needsValueArrayForwardResolution(native.symbol)) {
				var prefix = resolveForward(0);
				for (index in 0...prefix.length) fn.body.insert(index, prefix[index]);
			}
			context.functions.set(native.name, context.module.addFunction(fn));
		}
	}

	static function supports(symbol:String):Bool
		return WasmArraySemantics.isValueArrayOperation(symbol);

	/** A converted Dynamic array keeps its original header as a forwarding handle. */
	public static function resolveForward(array:Int):Array<WasmInstruction> return [
		LocalGet(array),
		I32Eqz,
		I32Eqz,
		If(null),
		LocalGet(array),
		I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
		I32Const(WasmLayout.VALUE_ARRAY_FORWARD_MARKER),
		I32Eq,
		If(null),
		LocalGet(array),
		I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
		LocalSet(array),
		End,
		End
	];

	public static function syncForwardLength():Array<WasmInstruction> return [
		LocalGet(0),
		I32Load(WasmLayout.VALUE_ARRAY_FORWARD_HEADER_OFFSET),
		I32Eqz,
		I32Eqz,
		If(null),
		LocalGet(0),
		I32Load(WasmLayout.VALUE_ARRAY_FORWARD_HEADER_OFFSET),
		LocalGet(0),
		I32Load(WasmLayout.ARRAY_LENGTH_OFFSET),
		I32Store(WasmLayout.ARRAY_LENGTH_OFFSET),
		End
	];

	static function checkLinearHeaderAndIndex(failure:WasmLinearFailure,
			results:Array<WasmValueType>):Array<WasmInstruction>
		return WasmArraySemantics.checkValueArrayHeaderAndIndex([LocalGet(0), I32Eqz], [
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
			I32Const(WasmLayout.VALUE_ARRAY_MARKER),
			I32Eq,
			I32Eqz
		], [
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_LENGTH_OFFSET)
		],
			failure.instructions(NullAccess, results), failure.instructions(IndexOutOfBounds, results));

	/** Stops the collector scanning a raw scalar payload block, whose bytes are no pointers. */
	static function clearScalarScanFlag(scalarLocal:Int):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [];
		WasmLinearGc.appendGcClearScanReferences(body, scalarLocal);
		return body;
	}

	/** Pushes `ceil(bitsExpr / 32) * 4` in i64 (32-bit aligned byte count). */
	static function alignedBytesI64(bitsExpr:Array<WasmInstruction>):Array<WasmInstruction>
		return WasmArraySemantics.ceilWordsI64(bitsExpr).concat([I64Const(4), I64Mul]);

	static function retype(module:WasmModule, native:IrNative, allocator:Int, failure:WasmLinearFailure):WasmFunction {
		if (native.arguments.length != WasmArraySemantics.VALUE_ARRAY_RETYPE_ARITY
			|| allocator < 0) throw new InternalError("Invalid Wasm32 value-array retype");
		var b = new WasmFunctionBuilder(native.name, {parameters: [for (_ in native.arguments) I32], results: [I32]}),
			resolved = b.local("resolved", I32),
			index = b.local("index", I32),
			size = b.local("size", I32),
			candidate = b.local("candidate", I32),
			accept = module.typeIndex({parameters: [I32], results: [I32]}),
			write = module.typeIndex({parameters: [I32, I32, I32, I32], results: []}),
			mismatch = failure.instructions(ElementTypeMismatch, b.type.results),
			invalidLayout = failure.instructions(InvalidValueArrayLayout, b.type.results);
		var loadDynamicElement:Array<WasmInstruction> = [
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
			LocalGet(index),
			I32Const(4),
			I32Mul,
			I32Add,
			I32Load(0)
		];
		b.emitAll([LocalGet(0), I32Eqz, If(null), I32Const(0), Return, End, LocalGet(0), LocalSet(resolved)]);
		b.emitAll(resolveForward(resolved));
		b.emitAll([
			LocalGet(resolved),
			I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
			I32Const(WasmLayout.VALUE_ARRAY_MARKER),
			I32Eq,
			If(null)
		]);
		for (pair in [
			{offset: WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET, arg: 1},
			{offset: WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET, arg: 2},
			{offset: WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET, arg: 3},
			{offset: WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET, arg: 5}
		])
			b.emitAll([LocalGet(resolved), I32Load(pair.offset), LocalGet(pair.arg), I32Eq, I32Eqz, If(null)]
				.concat(mismatch).concat([End]));
		var isScalarTarget:Array<WasmInstruction> = [
			LocalGet(1), I32Const(module.runtimeTypeId(I32)), I32Eq,
			LocalGet(1), I32Const(module.runtimeTypeId(I64)), I32Eq, I32Or,
			LocalGet(1), I32Const(module.runtimeTypeId(F32)), I32Eq, I32Or,
			LocalGet(1), I32Const(module.runtimeTypeId(F64)), I32Eq, I32Or,
			LocalGet(1), I32Const(module.runtimeTypeId(Bool)), I32Eq, I32Or
		];
		b.emitAll(WasmArraySemantics.validWordBits(4).concat([I32Eqz, If(null)]).concat(invalidLayout).concat([
			End,
			LocalGet(0),
			Return,
			End,
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET),
			I32Const(module.runtimeTypeId(Dyn)),
			I32Eq,
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET),
			LocalGet(1),
			I32Eq
		]).concat(isScalarTarget).concat([
			I32Eqz,
			I32And,
			I32Or,
			I32Eqz,
			If(null)
		]).concat(mismatch).concat([End]));
		for (arg in [6, 7, 8])
			b.emitAll([LocalGet(arg), I32Eqz, If(null)].concat(invalidLayout).concat([End]));
		b.emitAll([LocalGet(0), I32Load(WasmLayout.ARRAY_LENGTH_OFFSET), LocalSet(size)]);
		b.emitAll(WasmArraySemantics.retypeValidateLoop(index, size, loadDynamicElement, [
			LocalGet(8),
			I32Const(-2),
			I32And,
			I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET),
			CallIndirect(accept)
		], mismatch));
		b.emitAll([
			LocalGet(size),
			LocalGet(1),
			LocalGet(2),
			LocalGet(3),
			LocalGet(4),
			LocalGet(5),
			Call(allocator),
			LocalSet(candidate)
		]);
		for (pair in [
			{offset: WasmLayout.VALUE_ARRAY_READ_BRIDGE_OFFSET, arg: 6},
			{offset: WasmLayout.VALUE_ARRAY_WRITE_BRIDGE_OFFSET, arg: 7},
			{offset: WasmLayout.VALUE_ARRAY_ACCEPTS_BRIDGE_OFFSET, arg: 8}
		])
			b.emitAll([LocalGet(candidate), LocalGet(pair.arg), I32Store(pair.offset)]);
		b.emitAll(WasmArraySemantics.retypeCopyLoop(index, size, candidate, loadDynamicElement, [
			LocalGet(7),
			I32Const(-2),
			I32And,
			I32Load(WasmLayout.STATIC_CLOSURE_FUNCTION_OFFSET),
			CallIndirect(write)
		]));
		b.emitAll([
			LocalGet(candidate),
			LocalGet(0),
			I32Store(WasmLayout.VALUE_ARRAY_FORWARD_HEADER_OFFSET),
			LocalGet(0),
			LocalGet(candidate),
			I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
			LocalGet(0),
			LocalGet(1),
			I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET),
			LocalGet(0),
			I32Const(WasmLayout.VALUE_ARRAY_FORWARD_MARKER),
			I32Store(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
			LocalGet(0),
			Return
		]);
		return b.finish();
	}

	public static function build(module:WasmModule, native:IrNative, failure:WasmLinearFailure,
			allocator:Int = -1):WasmFunction {
		if (native.symbol == "__value_array_alloc") return allocate(module, native, allocator, failure);
		if (native.symbol == "__value_array_set_bridge") return setBridge(native, failure);
		if (WasmArraySemantics.isValueArrayValidityOperation(native.symbol))
			return buildValidity(native, failure);
		var symbol = native.symbol,
			access = WasmArraySemantics.parseValueArrayAccess(symbol),
			reference = access.reference,
			clear = access.clear,
			write = access.write,
			suffix = access.suffix,
			integer = access.integer,
			variableWidth = access.variableWidth;
		if (native.arguments.length != access.expectedArguments)
			throw new InternalError('Invalid Wasm32 value-array access $symbol');
		var results:Array<WasmValueType> = (switch (native.result) {
			case Void: true;
			default: false;
		}) ? [] : [WasmModuleSupport.requireValueType(native.result)],
			builder = new WasmFunctionBuilder(native.name, {
				parameters: [for (arg in native.arguments) WasmModuleSupport.requireValueType(arg)],
				results: results
			}),
			width = builder.local("width", I32), address = builder.local("address", I32),
			bits = builder.local("bits", I64);
		// Validate the array and logical element index before dereferencing the header.
		builder.emitAll(checkLinearHeaderAndIndex(failure, builder.type.results));
		if (!write) appendValidityCheck(builder, failure);
		if (reference) {
			builder.emitAll([
				LocalGet(2),
				I32Const(0),
				I32LtS,
				LocalGet(0),
				I32Load(WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET),
				LocalGet(2),
				I32LeS,
				I32Or,
				If(null)
			]);
			failure.emit(builder, InvalidValueArrayLayout);
			builder.emitAll([
				End,
				LocalGet(0),
				I32Load(WasmLayout.VALUE_ARRAY_REFERENCE_DATA_OFFSET),
				LocalGet(1),
				LocalGet(0),
				I32Load(WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET),
				I32Mul,
				LocalGet(2),
				I32Add,
				I32Const(4),
				I32Mul,
				I32Add
			]);
			if (write) builder.emitAll([clear ? I32Const(0) : LocalGet(3), I32Store(0)]);
			else builder.emit(I32Load(0));
			builder.return_();
			return builder.finish();
		}
		builder.emit(variableWidth ? LocalGet(3) : I32Const(access.fixedWidthBits));
		builder.localSet(width);
		builder.emitAll([
			LocalGet(2),
			I32Const(0),
			I32LtS,
			LocalGet(2),
			I32Const(7),
			I32And,
			I32Or
		].concat(WasmArraySemantics.validScalarWidth(width)).concat([
			I32Eqz,
			I32Or,
			LocalGet(2),
			I64ExtendI32S,
			LocalGet(width),
			I64ExtendI32S,
			I64Add,
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET),
			I64ExtendI32U,
			I64LeS,
			I32Eqz,
			I32Or
		]).concat(WasmArraySemantics.extraScalarWidthViolation(width, suffix)));
		builder.emit(If(null));
		failure.emit(builder, InvalidValueArrayLayout);
		builder.emitAll([
			End,
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
			LocalGet(1),
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET),
			I32Const(8),
			I32DivS,
			I32Mul,
			LocalGet(2),
			I32Const(8),
			I32DivS,
			I32Add,
			I32Add,
			LocalSet(address)
		]);
		if (write) {
			if (!clear) {
				builder.emit(LocalGet(variableWidth ? 4 : 3));
				builder.emitAll(WasmArraySemantics.scalarWriteToI64(suffix));
				builder.localSet(bits);
			}
			for (size in WasmArraySemantics.VALUE_ARRAY_SCALAR_WIDTHS) {
				builder.emitAll([LocalGet(width), I32Const(size), I32Eq, If(null), LocalGet(address), LocalGet(bits)]);
				if (size != 64) builder.emit(I32WrapI64);
				builder.emit(switch size {
					case 8: I32Store8(0);
					case 16: I32Store16(0);
					case 32: I32Store(0);
					default: I64Store(0);
				});
				builder.emit(End);
			}
		} else {
			for (size in WasmArraySemantics.VALUE_ARRAY_SCALAR_WIDTHS) {
				builder.emitAll([LocalGet(width), I32Const(size), I32Eq, If(null), LocalGet(address),
					switch size {
						case 8: I32Load8U(0);
						case 16: I32Load16U(0);
						case 32: I32Load(0);
						default: I64Load(0);
					}]);
				if (size != 64) builder.emit(I64ExtendI32U);
				builder.emitAll([LocalSet(bits), End]);
			}
			if (integer) builder.emitAll([LocalGet(4), If(null)]
				.concat(WasmArraySemantics.signExtendI64(bits, width)).concat([End]));
			builder.localGet(bits);
			builder.emitAll(WasmArraySemantics.scalarReadFromI64(suffix));
		}
		builder.return_();
		return builder.finish();
	}

	public static function newLike(allocator:Int, name:String):WasmFunction {
		var b = new WasmFunctionBuilder(name, {parameters: [I32, I32], results: [I32]}),
			result = b.local("result", I32);
		b.emitAll([
			LocalGet(1),
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET),
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET),
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET),
			I32Const(32),
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET),
			Call(allocator),
			LocalSet(result)
		]);
		for (offset in [
			WasmLayout.VALUE_ARRAY_READ_BRIDGE_OFFSET,
			WasmLayout.VALUE_ARRAY_WRITE_BRIDGE_OFFSET,
			WasmLayout.VALUE_ARRAY_ACCEPTS_BRIDGE_OFFSET
		])
			b.emitAll([LocalGet(result), LocalGet(0), I32Load(offset), I32Store(offset)]);
		b.emitAll([LocalGet(result), Return]);
		return b.finish();
	}

	public static function replaceCapacity(native:IrNative, allocator:Int, failure:WasmLinearFailure):WasmFunction {
		if (native.arguments.length != WasmArraySemantics.VALUE_ARRAY_REPLACE_CAPACITY_ARITY
			|| allocator < 0) throw new InternalError("Invalid Wasm32 value-array growth");
		var b = new WasmFunctionBuilder(native.name, {parameters: [I32, I32, I32], results: []}),
			oldCapacity = b.local("old-capacity", I32),
			capacity = b.local("capacity", I32),
			oldPayload = b.local("old-payload", I32),
			payload = b.local("payload", I32),
			scalarBytes = b.local("scalar-bytes", I32),
			refBytes = b.local("reference-bytes", I32),
			total = b.local("checked-size", I64),
			scalar = b.local("new-scalar", I32),
			references = b.local("new-references", I32),
			tooLarge = failure.instructions(ValueArrayTooLarge, []);
		b.emitAll([
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET),
			LocalSet(oldCapacity),
			LocalGet(1),
			LocalSet(capacity),
			LocalGet(oldCapacity),
			LocalGet(capacity),
			I32Eq,
			If(null),
			Return,
			End
		]);
		for (pair in [{cap: oldCapacity, dest: oldPayload}, {cap: capacity, dest: payload}]) {
			b.emitAll(alignedBytesI64([
				LocalGet(pair.cap),
				I64ExtendI32U,
				LocalGet(0),
				I32Load(WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET),
				I64ExtendI32U,
				I64Mul
			]).concat([LocalSet(total)])
				.concat(WasmArraySemantics.checkMaxI64(total, MAX_LINEAR_BYTES, tooLarge))
				.concat([LocalGet(total), I32WrapI64, LocalSet(pair.dest)]));
		}
		b.emitAll([
			LocalGet(payload),
			I64ExtendI32U,
			LocalSet(total),
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET),
			If(null),
			LocalGet(total)
		].concat(alignedBytesI64([
			LocalGet(capacity),
			I64ExtendI32U
		])).concat([
			I64Add,
			LocalSet(total),
			End
		])
			.concat(WasmArraySemantics.checkMaxI64(total, MAX_LINEAR_BYTES, tooLarge))
			.concat([
				LocalGet(total),
				I32WrapI64,
				LocalSet(scalarBytes),
				LocalGet(capacity),
				I64ExtendI32U,
				LocalGet(0),
				I32Load(WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET),
				I64ExtendI32U,
				I64Mul,
				I64Const(4),
				I64Mul,
				LocalSet(total)
			])
			.concat(WasmArraySemantics.checkMaxI64(total, MAX_LINEAR_BYTES, tooLarge))
			.concat([
				LocalGet(total),
				I32WrapI64,
				LocalSet(refBytes),
				LocalGet(scalarBytes),
				Call(allocator),
				LocalSet(scalar)
			])
			.concat(clearScalarScanFlag(scalar))
			.concat([
				LocalGet(refBytes),
				I32Eqz,
				I32Eqz,
				If(null),
				LocalGet(refBytes),
				I32Const(WasmLayout.GC_BLOCK_OWNER_WORD_SIZE),
				I32Add,
				Call(allocator),
				LocalSet(references)
			]));
		WasmLinearGc.appendGcContainerOwner(b.body, references, 0);
		b.emitAll([
			End,
			LocalGet(scalar),
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
			LocalGet(oldPayload),
			MemoryCopy,
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET),
			If(null),
			LocalGet(scalar),
			LocalGet(payload),
			I32Add,
			LocalGet(0),
			I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
			LocalGet(oldPayload),
			I32Add
		].concat(alignedBytesI64([
			LocalGet(oldCapacity),
			I64ExtendI32U
		])).concat([
			I32WrapI64,
			MemoryCopy,
			End,
			LocalGet(refBytes),
			I32Eqz,
			I32Eqz,
			If(null),
			LocalGet(references),
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_REFERENCE_DATA_OFFSET),
			LocalGet(oldCapacity),
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET),
			I32Mul,
			I32Const(4),
			I32Mul,
			MemoryCopy,
			End,
			LocalGet(0),
			LocalGet(scalar),
			I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
			LocalGet(0),
			LocalGet(references),
			I32Store(WasmLayout.VALUE_ARRAY_REFERENCE_DATA_OFFSET),
			LocalGet(0),
			LocalGet(capacity),
			I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
			Return
		]));
		return b.finish();
	}

	public static function allocate(module:WasmModule, native:IrNative, allocator:Int,
			failure:WasmLinearFailure):WasmFunction {
		if (native.arguments.length != WasmArraySemantics.VALUE_ARRAY_ALLOC_ARITY
			|| allocator < 0) throw new InternalError("Invalid Wasm32 value-array allocator");
		var b = new WasmFunctionBuilder(native.name, {parameters: [I32, I32, I32, I32, I32, I32], results: [I32]}),
			capacity = b.local("capacity", I32),
			scalarBytes = b.local("scalar-bytes", I32),
			refBytes = b.local("reference-bytes", I32),
			total = b.local("checked-size", I64),
			header = b.local("header", I32),
			scalar = b.local("scalar", I32),
			references = b.local("references", I32),
			tooLarge = failure.instructions(ValueArrayTooLarge, b.type.results);
		b.emitAll(WasmArraySemantics.validateValueArrayAllocMetadata(failure.instructions(InvalidValueArrayLayout,
			b.type.results)));
		b.emitAll(WasmArraySemantics.initialValueArrayCapacity(capacity));
		b.emitAll(alignedBytesI64([
			LocalGet(capacity),
			I64ExtendI32U,
			LocalGet(2),
			I64ExtendI32U,
			I64Mul
		]).concat([
			LocalSet(total),
			LocalGet(5),
			If(null),
			LocalGet(total)
		])
			.concat(alignedBytesI64([LocalGet(capacity), I64ExtendI32U]))
			.concat([I64Add, LocalSet(total), End])
			.concat(WasmArraySemantics.checkMaxI64(total, MAX_LINEAR_BYTES, tooLarge))
			.concat([
				LocalGet(total),
				I32WrapI64,
				LocalSet(scalarBytes),
				LocalGet(capacity),
				I64ExtendI32U,
				LocalGet(3),
				I64ExtendI32U,
				I64Mul,
				I64Const(4),
				I64Mul,
				LocalSet(total)
			])
			.concat(WasmArraySemantics.checkMaxI64(total, MAX_LINEAR_BYTES, tooLarge))
			.concat([
				LocalGet(total),
				I32WrapI64,
				LocalSet(refBytes),
				I32Const(WasmLayout.VALUE_ARRAY_HEADER_SIZE),
				Call(allocator),
				LocalSet(header),
				LocalGet(header),
				I32Const(module.runtimeTypeId(Array(Dyn))),
				I32Store(0),
				LocalGet(header),
				I32Const(WasmLayout.VALUE_ARRAY_MARKER),
				I32Store(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
				LocalGet(header),
				LocalGet(0),
				I32Store(WasmLayout.ARRAY_LENGTH_OFFSET),
				LocalGet(header),
				LocalGet(capacity),
				I32Store(WasmLayout.ARRAY_CAPACITY_OFFSET),
				LocalGet(header),
				LocalGet(1),
				I32Store(WasmLayout.ARRAY_ELEMENT_TYPE_OFFSET),
				LocalGet(header),
				LocalGet(2),
				I32Store(WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET),
				LocalGet(header),
				LocalGet(3),
				I32Store(WasmLayout.VALUE_ARRAY_REFERENCE_STRIDE_OFFSET),
				LocalGet(header),
				LocalGet(5),
				I32Store(WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET),
				LocalGet(scalarBytes),
				Call(allocator),
				LocalSet(scalar)
			])
			.concat(clearScalarScanFlag(scalar))
			.concat([
				LocalGet(header),
				LocalGet(scalar),
				I32Store(WasmLayout.ARRAY_DATA_POINTER_OFFSET),
				LocalGet(refBytes),
				I32Eqz,
				I32Eqz,
				If(null),
				LocalGet(refBytes),
				I32Const(WasmLayout.GC_BLOCK_OWNER_WORD_SIZE),
				I32Add,
				Call(allocator),
				LocalSet(references)
			]));
		WasmLinearGc.appendGcContainerOwner(b.body, references, header);
		b.emitAll([
			LocalGet(header),
			LocalGet(references),
			I32Store(WasmLayout.VALUE_ARRAY_REFERENCE_DATA_OFFSET),
			End,
			LocalGet(header),
			Return
		]);
		return b.finish();
	}

	static function setBridge(native:IrNative, failure:WasmLinearFailure):WasmFunction {
		if (native.arguments.length != WasmArraySemantics.VALUE_ARRAY_BRIDGE_ARITY)
			throw new InternalError("Invalid Wasm32 value-array bridge");
		var b = new WasmFunctionBuilder(native.name, {parameters: [I32, I32, I32, I32], results: []});
		b.emitAll([
			LocalGet(0),
			I32Eqz,
			LocalGet(1),
			I32Eqz,
			I32Or,
			LocalGet(2),
			I32Eqz,
			I32Or,
			LocalGet(3),
			I32Eqz,
			I32Or,
			If(null)
		].concat(failure.instructions(InvalidValueArrayLayout, [])).concat([
			End,
			LocalGet(0),
			I32Load(WasmLayout.VALUE_ARRAY_MARKER_OFFSET),
			I32Const(WasmLayout.VALUE_ARRAY_MARKER),
			I32Eq,
			I32Eqz,
			If(null)
		]).concat(failure.instructions(NotValueArray, [])).concat([End]));
		for (pair in [
			{offset: WasmLayout.VALUE_ARRAY_READ_BRIDGE_OFFSET, arg: 1},
			{offset: WasmLayout.VALUE_ARRAY_WRITE_BRIDGE_OFFSET, arg: 2},
			{offset: WasmLayout.VALUE_ARRAY_ACCEPTS_BRIDGE_OFFSET, arg: 3}
		])
			b.emitAll([LocalGet(0), LocalGet(pair.arg), I32Store(pair.offset)]);
		b.return_();
		return b.finish();
	}

	static function buildValidity(native:IrNative, failure:WasmLinearFailure):WasmFunction {
		if (native.arguments.length != WasmArraySemantics.VALUE_ARRAY_VALIDITY_ARITY)
			throw new InternalError('Invalid Wasm32 value-array validity operation ${native.symbol}');
		var builder = new WasmFunctionBuilder(native.name, {parameters: [I32, I32],
			results: (switch (native.result) {
				case Void: true;
				default: false;
			}) ? [] : [I32]}),
				address = builder.local("validity-address", I32), mask = builder.local("validity-mask", I32);
		builder.emitAll(checkLinearHeaderAndIndex(failure, builder.type.results));
		if (native.symbol == "__value_array_check_index") {
			builder.return_();
			return builder.finish();
		}
		builder.emitAll([LocalGet(0), I32Load(WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET), I32Eqz, If(null)]);
		if (native.symbol == "__value_array_is_initialized") builder.emit(I32Const(1));
		builder.emitAll([Return, End]);
		appendValidityAddress(builder);
		builder.localSet(address);
		builder.emitAll([I32Const(1), LocalGet(1), I32Const(7), I32And, I32Shl, LocalSet(mask)]);
		if (native.symbol == "__value_array_mark") builder.emitAll([
			LocalGet(address),
			LocalGet(address),
			I32Load8U(0),
			LocalGet(mask),
			I32Or,
			I32Store8(0)
		]);
		else {
			builder.emitAll([LocalGet(address), I32Load8U(0), LocalGet(mask), I32And, I32Eqz]);
			if (native.symbol == "__value_array_validate") {
				builder.emit(If(null));
				failure.emit(builder, NullAccess);
				builder.emit(End);
			} else builder.emit(I32Eqz);
		}
		builder.return_();
		return builder.finish();
	}

	public static function appendValidityAddress(builder:WasmFunctionBuilder, index:Int = 1, array:Int = 0):Void {
		builder.emitAll([LocalGet(array), I32Load(WasmLayout.ARRAY_DATA_POINTER_OFFSET)]
			.concat(alignedBytesI64([
				LocalGet(array),
				I32Load(WasmLayout.ARRAY_CAPACITY_OFFSET),
				I64ExtendI32U,
				LocalGet(array),
				I32Load(WasmLayout.VALUE_ARRAY_SCALAR_STRIDE_OFFSET),
				I64ExtendI32U,
				I64Mul
			]))
			.concat([
				I32WrapI64,
				I32Add,
				LocalGet(index),
				I32Const(8),
				I32DivS,
				I32Add
			]));
	}

	/** Validity bits follow the capacity-sized, 32-bit-aligned payload. */
	static function appendValidityCheck(builder:WasmFunctionBuilder, failure:WasmLinearFailure):Void {
		builder.emitAll([LocalGet(0), I32Load(WasmLayout.VALUE_ARRAY_VALIDITY_OFFSET), If(null)]);
		appendValidityAddress(builder);
		builder.emitAll([
			I32Load8U(0),
			LocalGet(1),
			I32Const(7),
			I32And,
			I32ShrU,
			I32Const(1),
			I32And,
			I32Eqz,
			If(null)
		]);
		failure.emit(builder, NullAccess);
		builder.emitAll([End, End]);
	}
}
