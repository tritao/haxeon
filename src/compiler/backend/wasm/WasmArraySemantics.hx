package compiler.backend.wasm;

import compiler.backend.wasm.WasmTypes.WasmInstruction;
import compiler.backend.wasm.WasmTypes.WasmValueType;
import compiler.backend.wasm.runtime.WasmRuntimeFailure;
import compiler.core.InternalError;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction.IrValueLaneRole;
import compiler.ir.IrTypeTools;

/** Parsed metadata for a `__value_array_{read,write,clear}_*` runtime native. */
typedef ValueArrayAccessInfo = {
	final reference:Bool;
	final clear:Bool;
	final write:Bool;
	final suffix:String;
	final integer:Bool;
	final variableWidth:Bool;
	final fixedWidthBits:Int;
	final expectedArguments:Int;
}

/**
 * Shared backend-agnostic Haxe dynamic-array and value-array semantics for Wasm32 (`linear/`) and Wasm GC (`gc/`).
 *
 * Holds operation tables, diagnostic spelling/messages, numeric widening/accepts rules, nested-array adoption
 * classification, and value-array layout/scalar-access rules without coupling to linear-memory or GC instructions.
 */
class WasmArraySemantics {
	/** Runtime natives implementing `Array<Dynamic>` views over exact array storage. */
	public static final DYNAMIC_OPERATIONS:Array<String> = [
		"__array_alloc_typed_ref",
		"__array_check_cast",
		"__array_get_any",
		"__array_set_any",
		"__array_push_any",
		"__array_unshift_any",
		"__array_insert_any",
		"__array_pop_any",
		"__array_shift_any",
		"__array_remove_at_any",
		"__array_concat_any",
		"__array_copy_any",
		"__array_slice_any",
		"__array_splice_any",
		"__array_reverse_any",
		"__array_resize_any"
	];

	public static inline final MSG_ELEMENT_TYPE_MISMATCH = "Array element type mismatch: ";
	public static inline final MSG_ARROW = " -> ";
	public static inline final MSG_ELEMENT_PREFIX = " (element ";
	public static inline final MSG_IS = " is ";
	public static inline final MSG_CLOSE_PAREN = ")";
	public static inline final MSG_CANT_CAST = "Can't cast ";
	public static inline final MSG_TO = " to ";
	public static inline final MSG_INDEX_OUT_OF_BOUNDS = "Array index out of bounds";
	public static inline final MSG_EMPTY_POP = "Array.pop on an empty array";
	public static inline final MSG_EMPTY_SHIFT = "Array.shift on an empty array";
	public static inline final MSG_NEGATIVE_RESIZE = "Array.resize length must be non-negative";

	/** Static diagnostic strings required by dynamic-array runtime checks. */
	public static final DYNAMIC_DIAGNOSTIC_MESSAGES:Array<String> = [
		MSG_ELEMENT_TYPE_MISMATCH,
		MSG_ARROW,
		MSG_ELEMENT_PREFIX,
		MSG_IS,
		MSG_CLOSE_PAREN,
		MSG_CANT_CAST,
		MSG_TO,
		MSG_INDEX_OUT_OF_BOUNDS,
		MSG_EMPTY_POP,
		MSG_EMPTY_SHIFT,
		MSG_NEGATIVE_RESIZE,
		"Int",
		"Int64",
		"Float",
		"Bool",
		"String",
		"Dynamic",
		"Array",
		"Function",
		"null",
		"Object"
	];

	public static inline final VALUE_ARRAY_MIN_INITIAL_CAPACITY = 4;
	public static inline final VALUE_ARRAY_ALLOC_ARITY = 6;
	public static inline final VALUE_ARRAY_RETYPE_ARITY = 9;
	public static inline final VALUE_ARRAY_BRIDGE_ARITY = 4;
	public static inline final VALUE_ARRAY_VALIDITY_ARITY = 2;
	public static inline final VALUE_ARRAY_REPLACE_CAPACITY_ARITY = 3;

	public static final VALUE_ARRAY_SCALAR_WIDTHS:Array<Int> = [8, 16, 32, 64];
	public static final VALUE_ARRAY_WORD_BITS:Array<Int> = [32, 64];

	/** Core runtime types whose Haxe names are always present in dynamic-array type-name lookup tables. */
	public static final CORE_NAMED_TYPES:Array<IrType> = [I32, I64, F64, Bool, Bytes, Dyn];

	/** Canonical boxed primitive families checked by dynamic-array encode/diagnostic paths. */
	public static final PRIMITIVE_BOX_TYPES:Array<IrType> = [I32, Bool, I64, F64];

	/** Unboxed scalar element types that a value-array cannot be cast to in `__array_check_cast`. */
	public static final SCALAR_ELEMENT_TYPES:Array<IrType> = [I32, I64, F32, F64, Bool, I8, U8, I16, U16, U32, U64];

	public static inline final TYPE_NAME_HELPER = "__haxeon_array_type_name";
	public static inline final CAST_MESSAGE_HELPER = "__haxeon_array_cast_message";
	public static inline final VALUE_TYPE_NAME_HELPER = "__haxeon_value_type_name";

	public static function isDynamicOperation(name:String):Bool
		return DYNAMIC_OPERATIONS.indexOf(name) >= 0;

	public static function usesDynamicArrays(program:IrProgram, ?usedNatives:Map<String, Bool>):Bool {
		for (native in program.natives)
			if ((usedNatives == null || usedNatives.exists(native.name)) && isDynamicOperation(native.name))
				return true;
		return false;
	}

	/** Whether a dynamic-array operation needs forwarding resolution on its receiver before dispatching. */
	public static function needsDynamicArrayForwardResolution(name:String):Bool
		return name != "__array_alloc_typed_ref";

	/** Whether a dynamic-array operation reads elements through the value-array read bridge. */
	public static function isDynamicValueReadOperation(name:String):Bool
		return name == "__array_pop_any" || name == "__array_shift_any" || name == "__array_concat_any";

	/** Metadata for `__array_{push,unshift,insert}_any`, or null for other operations. */
	public static function valueOperationSpec(name:String):Null<{operation:String, positioned:Bool}>
		return switch name {
			case "__array_push_any": {operation: "push", positioned: false};
			case "__array_unshift_any": {operation: "unshift", positioned: false};
			case "__array_insert_any": {operation: "insert", positioned: true};
			default: null;
		};

	/** Metadata for `__array_{pop,shift}_any`, or null for other operations. */
	public static function takeOperationSpec(name:String):Null<{
		operation:String,
		first:Bool,
		emptyMessage:String,
		emptyFailure:WasmRuntimeFailure
	}>
		return switch name {
			case "__array_pop_any": {
				operation: "pop",
				first: false,
				emptyMessage: MSG_EMPTY_POP,
				emptyFailure: EmptyPop
			};
			case "__array_shift_any": {
				operation: "shift",
				first: true,
				emptyMessage: MSG_EMPTY_SHIFT,
				emptyFailure: EmptyShift
			};
			default: null;
		};

	/** Metadata for storage-preserving `__array_{copy,slice,splice}_any`, or null for other operations. */
	public static function storageOperationSpec(name:String):Null<{
		operation:String,
		lane:IrValueLaneRole,
		extraArgCount:Int
	}>
		return switch name {
			case "__array_copy_any": {operation: "copy", lane: IrValueLaneRole.Copy, extraArgCount: 0};
			case "__array_slice_any": {operation: "slice", lane: IrValueLaneRole.Slice, extraArgCount: 2};
			case "__array_splice_any": {operation: "splice", lane: IrValueLaneRole.Splice, extraArgCount: 2};
			default: null;
		};

	public static function encodeHelperName(kind:WasmValueType, reference:Bool = false):String
		return "__haxeon_array_encode_" + (reference ? "ref" : switch kind {
			case F64: "f64";
			case F32: "f32";
			case I64: "i64";
			default: "i32";
		});

	public static function arrayNestingDepth(type:IrType):Int
		return switch type {
			case Array(element): 1 + arrayNestingDepth(element);
			default: 0;
		};

	/** Extract `(arrayType, nestedElement)` pairs for every nested array type in `types`. */
	public static function nestedArrayTypes(types:Array<IrType>,
			resolveRuntimeType:Bool = false):Array<{
				array:IrType,
				element:IrType
			}> {
		var result:Array<{array:IrType, element:IrType}> = [];
		for (type in types) {
			var element = nestedElement(type, resolveRuntimeType);
			if (element != null)
				result.push({array: type, element: element});
		}
		return result;
	}

	/**
	 * Push `index < 0 || !(index < length)` onto the stack, using `loadLength` to read the array length.
	 */
	public static function indexOutOfBoundsCondition(indexLocal:Int,
			loadLength:Array<WasmInstruction>):Array<WasmInstruction>
		return [LocalGet(indexLocal), I32Const(0), I32LtS, LocalGet(indexLocal)].concat(loadLength)
			.concat([I32LtS, I32Eqz, I32Or]);

	/**
	 * Clamp a Haxe `Array.insert(pos, x)` index into `[0, length]`, storing the clamped position in `targetLocal`.
	 * Negative positions count from `length` (`pos += length`), then clamp below 0 to 0 and above `length` to `length`.
	 */
	public static function clampInsertIndex(positionLocal:Int, lengthLocal:Int,
			targetLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(positionLocal),
			LocalSet(targetLocal),
			LocalGet(targetLocal),
			I32Const(0),
			I32LtS,
			If(null),
			LocalGet(targetLocal),
			LocalGet(lengthLocal),
			I32Add,
			LocalSet(targetLocal),
			End,
			LocalGet(targetLocal),
			I32Const(0),
			I32LtS,
			If(null),
			I32Const(0),
			LocalSet(targetLocal),
			End,
			LocalGet(lengthLocal),
			LocalGet(targetLocal),
			I32LtS,
			If(null),
			LocalGet(lengthLocal),
			LocalSet(targetLocal),
			End
		];

	/** Counted loop `for (indexLocal = 0; indexLocal < length; indexLocal++)` around `body`. */
	public static function countedLoop(indexLocal:Int, loadLength:Array<WasmInstruction>,
			body:Array<WasmInstruction>):Array<WasmInstruction>
		return [
			I32Const(0),
			LocalSet(indexLocal),
			Block(null),
			Loop(null),
			LocalGet(indexLocal)
		].concat(loadLength).concat([
			I32LtS,
			I32Eqz,
			BrIf(1)
		]).concat(body).concat([
			LocalGet(indexLocal),
			I32Const(1),
			I32Add,
			LocalSet(indexLocal),
			Br(0),
			End,
			End
		]);

	/** Haxe spelling for array diagnostics, as `hx_array_type_name` prints it. */
	public static function staticTypeName(type:IrType):String
		return switch type {
			case I32: "Int";
			case I64: "Int64";
			case F64: "Float";
			case F32: "Float32";
			case I8: "Int8";
			case U8: "UInt8";
			case I16: "Int16";
			case U16: "UInt16";
			case U32: "UInt32";
			case U64: "UInt64";
			case Bool: "Bool";
			case Bytes: "String";
			case Dyn: "Dynamic";
			case Array(_): "Array";
			case Function(_, _): "Function";
			case Obj(nameSym): WasmModuleSupport.runtimeClassName(nameSym.name());
			case Enum(nameSym), EnumTag(nameSym), Virtual(nameSym), Abstract(nameSym): nameSym.name();
			default: "Object";
		};

	/** Whether `type` is floating-point unboxed array storage (`Float` or `Float32`). */
	public static function isFloatStorage(type:IrType):Bool
		return type.match(F64 | F32);

	/**
	 * Primitive box families accepted without loss of meaning by `element` storage (`hx_array_accepts`):
	 * integer storage rejects Float, float storage widens Int/Int64, and Bool storage accepts only Bool.
	 */
	public static function acceptedPrimitiveBoxes(element:IrType):Array<IrType>
		return switch element {
			case Bool: [Bool];
			case F64, F32: [I32, I64, F64];
			default: [I32, I64];
		};

	/**
	 * The element of the arrays storage of `type` holds, when that storage records it (ADR 0034): every array of
	 * arrays except `Array<Dynamic>`, which holds arrays of any storage. Null for any other type.
	 */
	public static function nestedElement(type:IrType, resolveRuntimeType:Bool = false):Null<IrType>
		return switch (resolveRuntimeType ? IrTypeTools.runtimeType(type) : type) {
			case Array(Dyn): null;
			case Array(element): element;
			default: null;
		};

	/** Whether `symbol` is a value-array runtime native supported by both Wasm backends. */
	public static function isValueArrayOperation(symbol:String):Bool
		return switch symbol {
			case "__value_array_alloc", "__value_array_set_bridge", "__value_array_retype",
				"__value_array_read_ref", "__value_array_write_ref", "__value_array_clear_ref",
				"__value_array_prepare_write", "__value_array_clear", "__value_array_resize",
				"__value_array_insert_empty", "__value_array_copy", "__value_array_slice",
				"__value_array_reverse", "__value_array_concat", "__value_array_splice",
				"__value_array_remove_at":
				true;
			default:
				isValueArrayValidityOperation(symbol) || isValueArrayScalarOperation(symbol);
		};

	public static function isValueArrayValidityOperation(symbol:String):Bool
		return switch symbol {
			case "__value_array_validate", "__value_array_check_index", "__value_array_is_initialized",
				"__value_array_mark":
				true;
			default:
				false;
		};

	public static function isValueArrayScalarOperation(symbol:String):Bool
		return switch symbol {
			case "__value_array_read_i32", "__value_array_write_i32", "__value_array_read_i64",
				"__value_array_write_i64", "__value_array_read_bool", "__value_array_write_bool",
				"__value_array_read_f32", "__value_array_write_f32", "__value_array_read_f64",
				"__value_array_write_f64", "__value_array_read_ptr", "__value_array_write_ptr",
				"__value_array_read_type", "__value_array_write_type", "__value_array_read_callback",
				"__value_array_write_callback", "__value_array_clear_scalar":
				true;
			default:
				false;
		};

	/** Allocation and retype handle their own forwarding; all other value-array ops resolve the receiver first. */
	public static function needsValueArrayForwardResolution(symbol:String):Bool
		return symbol != "__value_array_alloc" && symbol != "__value_array_retype";

	/** Synthetic `__value_array_alloc` descriptor used internally by retype helpers. */
	public static function valueArrayAllocNative(name:String):IrNative
		return {
			name: name,
			library: "haxeon_runtime",
			symbol: "__value_array_alloc",
			arguments: [I32, TypeRef, I32, I32, I32, Bool],
			result: Array(Dyn)
		};

	/** Parse a `__value_array_{read,write,clear}_*` symbol into its access kind, width rules, and arity. */
	public static function parseValueArrayAccess(symbol:String):ValueArrayAccessInfo {
		var reference = symbol.endsWith("_ref"),
			clear = symbol.startsWith("__value_array_clear_"),
			write = clear || symbol.startsWith("__value_array_write_"),
			suffix = reference ? "ref" : clear
				? "clear" : symbol.removePrefix(write ? "__value_array_write_" : "__value_array_read_"),
			integer = suffix == "i32" || suffix == "i64",
			variableWidth = integer || suffix == "ptr" || suffix == "type" || suffix == "clear",
			fixedWidthBits = suffix == "bool" ? 8 : suffix == "f32" || suffix == "callback" ? 32 : 64,
			expectedArguments = 3 + (variableWidth ? 1 : 0) + (write && !clear ? 1 : 0) + (!write && integer ? 1 : 0);
		return {
			reference: reference,
			clear: clear,
			write: write,
			suffix: suffix,
			integer: integer,
			variableWidth: variableWidth,
			fixedWidthBits: fixedWidthBits,
			expectedArguments: expectedArguments
		};
	}

	/** Convert a typed scalar write operand on the stack into unsigned 64-bit storage bits. */
	public static function scalarWriteToI64(suffix:String):Array<WasmInstruction>
		return switch suffix {
			case "i32", "bool", "ptr", "type", "callback": [I64ExtendI32U];
			case "i64": [];
			case "f32": [I32ReinterpretF32, I64ExtendI32U];
			case "f64": [I64ReinterpretF64];
			default: throw new InternalError('Unsupported value-array scalar write $suffix');
		};

	/** Convert 64-bit storage bits on the stack back to the typed scalar read result. */
	public static function scalarReadFromI64(suffix:String):Array<WasmInstruction>
		return switch suffix {
			case "i32", "ptr", "type", "callback": [I32WrapI64];
			case "bool": [I64Eqz, I32Eqz];
			case "i64": [];
			case "f32": [I32WrapI64, F32ReinterpretI32];
			case "f64": [F64ReinterpretI64];
			default: throw new InternalError('Unsupported value-array scalar read $suffix');
		};

	/** Sign-extend the low `width` bits of `bits` (i64) in place. */
	public static function signExtendI64(bits:Int, width:Int):Array<WasmInstruction>
		return [
			LocalGet(bits),
			I64Const(64),
			LocalGet(width),
			I64ExtendI32U,
			I64Sub,
			I64Shl,
			I64Const(64),
			LocalGet(width),
			I64ExtendI32U,
			I64Sub,
			I64ShrS,
			LocalSet(bits)
		];

	/** Push `local == 8 || local == 16 || local == 32 || local == 64`. */
	public static function validScalarWidth(widthLocal:Int):Array<WasmInstruction> {
		var result:Array<WasmInstruction> = [];
		for (index in 0...VALUE_ARRAY_SCALAR_WIDTHS.length) {
			result.push(LocalGet(widthLocal));
			result.push(I32Const(VALUE_ARRAY_SCALAR_WIDTHS[index]));
			result.push(I32Eq);
			if (index > 0)
				result.push(I32Or);
		}
		return result;
	}

	/** Push `local == 32 || local == 64`. */
	public static function validWordBits(wordBitsLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(wordBitsLocal),
			I32Const(VALUE_ARRAY_WORD_BITS[0]),
			I32Eq,
			LocalGet(wordBitsLocal),
			I32Const(VALUE_ARRAY_WORD_BITS[1]),
			I32Eq,
			I32Or
		];

	/** Extra OR-chained width constraint for `i32`, `ptr`, and `type` scalar accesses. */
	public static function extraScalarWidthViolation(widthLocal:Int, suffix:String):Array<WasmInstruction>
		return if (suffix == "i32") [LocalGet(widthLocal), I32Const(32), I32LeS, I32Eqz, I32Or];
	else if (suffix == "ptr" || suffix == "type") [LocalGet(widthLocal), I32Const(32), I32Eq, I32Eqz, I32Or];
	else [];

	/** Validates `__value_array_alloc` arguments (0=len, 2=scalarStride, 3=refStride, 4=wordBits), trapping on invalid metadata. */
	public static function validateValueArrayAllocMetadata(onInvalid:Array<WasmInstruction>):Array<WasmInstruction>
		return [
			LocalGet(0),
			I32Const(0),
			I32LtS,
			LocalGet(2),
			I32Const(0),
			I32LtS,
			I32Or,
			LocalGet(2),
			I32Const(7),
			I32And,
			I32Or,
			LocalGet(3),
			I32Const(0),
			I32LtS,
			I32Or
		].concat(validWordBits(4)).concat([
			I32Eqz,
			I32Or,
			If(null)
		]).concat(onInvalid).concat([End]);

	/** Sets `capacityLocal = max(VALUE_ARRAY_MIN_INITIAL_CAPACITY, arg0)`. */
	public static function initialValueArrayCapacity(capacityLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(0),
			I32Const(VALUE_ARRAY_MIN_INITIAL_CAPACITY),
			I32LtS,
			If(I32),
			I32Const(VALUE_ARRAY_MIN_INITIAL_CAPACITY),
			Else,
			LocalGet(0),
			End,
			LocalSet(capacityLocal)
		];

	/** Pushes `ceil(countExpr / wordBits)` in i64; when `wordBitsExpr` is null, uses 32-bit words. */
	public static function ceilWordsI64(countExpr:Array<WasmInstruction>,
			?wordBitsExpr:Array<WasmInstruction>):Array<WasmInstruction>
		return if (wordBitsExpr == null)
			countExpr.concat([I64Const(31), I64Add, I64Const(32), I64DivS]);
	else
		countExpr.concat(wordBitsExpr)
			.concat([I64Const(1), I64Sub, I64Add])
			.concat(wordBitsExpr)
			.concat([I64DivS]);

	/** Emits `onTooLarge` if `totalLocal > maxSize` (signed i64). */
	public static function checkMaxI64(totalLocal:Int, maxSize:Int,
			onTooLarge:Array<WasmInstruction>):Array<WasmInstruction>
		return [LocalGet(totalLocal), I64Const(maxSize), I64LeS, I32Eqz, If(null)]
			.concat(onTooLarge)
			.concat([End]);

	/** Checks null receiver and logical index bounds `[0, length)` (plus optional `extraInvalid` predicate). */
	public static function checkValueArrayHeaderAndIndex(isNull:Array<WasmInstruction>,
			extraInvalid:Array<WasmInstruction>, loadLength:Array<WasmInstruction>,
			onNull:Array<WasmInstruction>, onOutOfBounds:Array<WasmInstruction>):Array<WasmInstruction> {
		var bounds:Array<WasmInstruction> = [LocalGet(1), I32Const(0), I32LtS];
		if (extraInvalid.length > 0)
			bounds = extraInvalid.concat(bounds).concat([I32Or]);
		return isNull.concat([If(null)])
			.concat(onNull)
			.concat([End])
			.concat(bounds)
			.concat(loadLength)
			.concat([LocalGet(1), I32LeS, I32Or, If(null)])
			.concat(onOutOfBounds)
			.concat([End]);
	}

	/** Validates every element `[0, sizeLocal)` via `callAccept` during `__value_array_retype`. */
	public static function retypeValidateLoop(indexLocal:Int, sizeLocal:Int, loadItem:Array<WasmInstruction>,
			callAccept:Array<WasmInstruction>, onMismatch:Array<WasmInstruction>):Array<WasmInstruction>
		return [
			Block(null),
			Loop(null),
			LocalGet(indexLocal),
			LocalGet(sizeLocal),
			I32Eq,
			BrIf(1)
		].concat(loadItem)
			.concat(callAccept)
			.concat([I32Eqz, If(null)])
			.concat(onMismatch)
			.concat([
				End,
				LocalGet(indexLocal),
				I32Const(1),
				I32Add,
				LocalSet(indexLocal),
				Br(0),
				End,
				End
			]);

	/** Copies every element `[0, sizeLocal)` into `candidateLocal` via `callWrite` during `__value_array_retype`. */
	public static function retypeCopyLoop(indexLocal:Int, sizeLocal:Int, candidateLocal:Int,
			loadItem:Array<WasmInstruction>, callWrite:Array<WasmInstruction>):Array<WasmInstruction>
		return [
			I32Const(0),
			LocalSet(indexLocal),
			Block(null),
			Loop(null),
			LocalGet(indexLocal),
			LocalGet(sizeLocal),
			I32Eq,
			BrIf(1),
			LocalGet(candidateLocal),
			LocalGet(indexLocal)
		].concat(loadItem)
			.concat([I32Const(0)])
			.concat(callWrite)
			.concat([
				LocalGet(indexLocal),
				I32Const(1),
				I32Add,
				LocalSet(indexLocal),
				Br(0),
				End,
				End
			]);

	/** Prepends `prefix` instructions to the start of `body` in order. */
	public static function prependInstructions(body:Array<WasmInstruction>, prefix:Array<WasmInstruction>):Void {
		for (index in 0...prefix.length)
			body.insert(index, prefix[index]);
	}

	/** Emits the lane-failure dispatch table shared by `WasmGcLaneStorage` and `WasmLinearLaneStorage`. */
	public static function emitLaneFailDispatch(emitFailure:(WasmRuntimeFailure) -> Array<WasmInstruction>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [];
		for (code in 0...WasmRuntimeFailure.LANE_FAILURES.length)
			body = body.concat([LocalGet(0), I32Const(code), I32Eq, If(null)])
				.concat(emitFailure(WasmRuntimeFailure.LANE_FAILURES[code]))
				.concat([End]);
		return body.concat(emitFailure(InvalidLaneFailure));
	}

	/** Emits `1 & (pair_0_eq) & (pair_1_eq) & ...` for `count` field comparisons. */
	public static function emitFieldEqualityChain(count:Int,
			loadPair:(Int) -> Array<WasmInstruction>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [I32Const(1)];
		for (index in 0...count)
			body = body.concat(loadPair(index)).concat([I32Eq, I32And]);
		return body;
	}

	/** Traps with `onNull` if any argument local in `args` satisfies `isNull(arg)`. */
	public static function emitCheckNonNullArgs(args:Array<Int>, isNull:(Int) -> Array<WasmInstruction>,
			onNull:Array<WasmInstruction>):Array<WasmInstruction> {
		var body:Array<WasmInstruction> = [];
		for (arg in args)
			body = body.concat(isNull(arg)).concat([If(null)]).concat(onNull).concat([End]);
		return body;
	}

	/** Calls `__value_array_alloc(lengthLocal, arg1..arg5)` and stores the result in `candidateLocal`. */
	public static function emitCallValueArrayAllocator(lengthLocal:Int, allocator:Int,
			candidateLocal:Int):Array<WasmInstruction>
		return [
			LocalGet(lengthLocal),
			LocalGet(1),
			LocalGet(2),
			LocalGet(3),
			LocalGet(4),
			LocalGet(5),
			Call(allocator),
			LocalSet(candidateLocal)
		];

	/**
	 * Validates dynamic scalar access arguments (`arg2` bit offset, `widthLocal`, and stride bounds) for
	 * `__value_array_{read,write,clear}_*`, running `onInvalid` when any check fails.
	 */
	public static function emitScalarAccessBoundsCheck(widthLocal:Int, suffix:String,
			loadStride:Array<WasmInstruction>, onInvalid:Array<WasmInstruction>,
			signedOffsetExtend:Bool):Array<WasmInstruction>
		return [
			LocalGet(2),
			I32Const(0),
			I32LtS,
			LocalGet(2),
			I32Const(7),
			I32And,
			I32Or
		].concat(validScalarWidth(widthLocal)).concat([
			I32Eqz,
			I32Or,
			LocalGet(2),
			signedOffsetExtend ? I64ExtendI32S : I64ExtendI32U,
			LocalGet(widthLocal),
			signedOffsetExtend ? I64ExtendI32S : I64ExtendI32U,
			I64Add
		]).concat(loadStride).concat([
			I64ExtendI32U,
			I64LeS,
			I32Eqz,
			I32Or
		]).concat(extraScalarWidthViolation(widthLocal, suffix)).concat([If(null)]).concat(onInvalid).concat([End]);

	/** Wasm numeric conversion instructions from boxed `source` scalar to `target` scalar. */
	public static function numericConversion(source:WasmValueType, target:WasmValueType,
			normalizeBool:Bool = false):Array<WasmInstruction>
		return switch [source, target] {
			case [I32, I32]: normalizeBool ? [I32Eqz, I32Eqz] : [];
			case [I64, I32]: [I32WrapI64];
			case [F64, I32]: [I32FromF64];
			case [I32, I64]: [I64ExtendI32S];
			case [I64, I64]: [];
			case [F64, I64]: [I64FromF64];
			case [I32, F64]: [F64ConvertI32S];
			case [I64, F64]: [F64ConvertI64S];
			case [F64, F64]: [];
			case [I32, F32]: [F64ConvertI32S, F32DemoteF64];
			case [I64, F32]: [F64ConvertI64S, F32DemoteF64];
			case [F64, F32]: [F32DemoteF64];
			default: throw new InternalError('Unsupported Wasm dynamic array numeric conversion from $source to $target');
		};

	/** Two-pointer in-place array reverse loop (`left = 0; right = length - 1; while (left < right) { swap; left++; right--; }`). */
	public static function emitReverseLoop(leftLocal:Int, rightLocal:Int, loadLength:Array<WasmInstruction>,
			swapBody:Array<WasmInstruction>):Array<WasmInstruction>
		return [I32Const(0), LocalSet(leftLocal)].concat(loadLength).concat([
			I32Const(1),
			I32Sub,
			LocalSet(rightLocal),
			Block(null),
			Loop(null),
			LocalGet(leftLocal),
			LocalGet(rightLocal),
			I32LtS,
			I32Eqz,
			BrIf(1)
		]).concat(swapBody).concat([
			LocalGet(leftLocal),
			I32Const(1),
			I32Add,
			LocalSet(leftLocal),
			LocalGet(rightLocal),
			I32Const(1),
			I32Sub,
			LocalSet(rightLocal),
			Br(0),
			End,
			End
		]);

	/** Computes insertion position for dynamic `push` (`length`), `unshift` (`0`), or `insert` (`positionedLocal`). */
	public static function emitDynamicValueArrayPosition(operation:String, loadLength:Array<WasmInstruction>,
			positionedLocal:Int, targetLocal:Int):Array<WasmInstruction>
		return if (operation == "push")
			loadLength.concat([LocalSet(targetLocal)]);
	else if (operation == "unshift")
		[I32Const(0), LocalSet(targetLocal)];
	else
		[LocalGet(positionedLocal), LocalSet(targetLocal)];

	/** Tail of dynamic `pop` / `shift` on a value array: removes first/last slot via `Splice` or `Resize` and returns `savedLocal`. */
	public static function emitDynamicValueArrayTakeTail(first:Bool, arrayLocal:Int, positionLocal:Int,
			savedLocal:Int, spliceFn:Int, resizeFn:Int):Array<WasmInstruction>
		return [LocalGet(arrayLocal)].concat(first ? [
			I32Const(0),
			I32Const(1),
			Call(spliceFn),
			Drop
		] : [
			LocalGet(positionLocal),
			Call(resizeFn)
		]).concat([
			LocalGet(savedLocal),
			Return
		]);

	/**
	 * Fast path for dynamic `concat` when both `leftLocal` and `rightLocal` are compatible value arrays: returns the
	 * lane `Concat` result directly.
	 */
	public static function emitCompatibleValueArrayConcat(leftLocal:Int, rightLocal:Int,
			isValueArray:(Int) -> Array<WasmInstruction>, compatibleFn:Int, concatFn:Int):Array<WasmInstruction>
		return isValueArray(leftLocal)
			.concat(isValueArray(rightLocal))
			.concat([
				I32And,
				If(null),
				LocalGet(leftLocal),
				LocalGet(rightLocal),
				Call(compatibleFn),
				If(null),
				LocalGet(leftLocal),
				LocalGet(rightLocal),
				Call(concatFn),
				Return,
				End,
				End
			]);

	/**
	 * Computes `ceil(countExpr / wordBits) * unitScale` into `totalLocal` (i64), traps with `onTooLarge` if it exceeds
	 * `maxSize`, and stores the wrapped `i32` into `outLocal`.
	 */
	public static function emitCheckedScaledWords(countExpr:Array<WasmInstruction>,
			wordBitsExpr:Null<Array<WasmInstruction>>, unitScale:Int, totalLocal:Int, maxSize:Int,
			onTooLarge:Array<WasmInstruction>, outLocal:Int):Array<WasmInstruction> {
		var expr = ceilWordsI64(countExpr, wordBitsExpr);
		if (unitScale != 1)
			expr = expr.concat([I64Const(unitScale), I64Mul]);
		return expr.concat([LocalSet(totalLocal)])
			.concat(checkMaxI64(totalLocal, maxSize, onTooLarge))
			.concat([LocalGet(totalLocal), I32WrapI64, LocalSet(outLocal)]);
	}

	/**
	 * Computes `capLocal * loadStride * unitScale` in i64 into `totalLocal`, traps with `onTooLarge` if it exceeds
	 * `maxSize`, and stores the wrapped `i32` into `outLocal`.
	 */
	public static function emitCheckedRefLaneSize(capLocal:Int, loadStride:Array<WasmInstruction>, unitScale:Int,
			totalLocal:Int, maxSize:Int, onTooLarge:Array<WasmInstruction>, outLocal:Int):Array<WasmInstruction> {
		var expr:Array<WasmInstruction> = [LocalGet(capLocal), I64ExtendI32U].concat(loadStride)
			.concat([I64ExtendI32U, I64Mul]);
		if (unitScale != 1)
			expr = expr.concat([I64Const(unitScale), I64Mul]);
		return expr.concat([LocalSet(totalLocal)])
			.concat(checkMaxI64(totalLocal, maxSize, onTooLarge))
			.concat([LocalGet(totalLocal), I32WrapI64, LocalSet(outLocal)]);
	}
}
