package compiler.backend.hl.lower;

import compiler.core.InternalError;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrCNativeArgumentMode;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrType;
import compiler.ir.IrArrayNatives;
import compiler.ir.IrBody;
import compiler.ir.IrIntrinsic;
import compiler.ir.IrOpcode;
import compiler.ir.IrValueId;

/** A C value as an ordinary C call's signature string names it, the runtime's `haxeon_native_type` (`native_call.c`). */
enum abstract CValueCode(Int) from Int to Int {
	var Void = 0;
	var I8 = 1;
	var U8 = 2;
	var I16 = 3;
	var U16 = 4;
	var I32 = 5;
	var U32 = 6;
	var I64 = 7;
	var U64 = 8;
	var F32 = 9;
	var F64 = 10;
	var Pointer = 11;
}

/**
 * An ordinary C function both HashLink backends call directly (`HlLoweringDecisions.directCNative`): the C value of each
 * argument and of the result. The native table holds it as a plain C function (`HlLoweringDecisions.PLAIN_C_LIBRARY`).
 */
typedef DirectCNative = {
	final arguments:Array<CValueCode>;
	final result:CValueCode;
}

/** What a call lowers to in both HashLink backends (`HlLoweringDecisions.classifyCall`). */
enum HlCallKind {
	/** `IrReceiverCheck`: a null check of the receiver, unless proved non-null. */
	ReceiverCheck;

	/** `IrReceiverCheck.STRING_LENGTH`: the string's length field, read after a null check unless proved non-null. */
	StringLength;

	/** `__string_equal`: true for the same String object without the runtime's call, else the runtime's comparison. */
	StringEqual;

	/** `__string_hash`: the hash the string keeps, else the runtime's, which computes and keeps it. */
	StringHash;

	/** `__string_char_code_at`: UTF-16 code unit read in place after null and unsigned bounds checks, else -1. */
	StringCharCodeAt;

	/** `IrReferenceIdentity`: whether two references are the same object. */
	ReferenceIdentity;

	/** `IrClassTypeTests.CLASS_ID`: the class id of a value, -1 when it is no object of a class. */
	ObjectClassId;

	/** `IrScalarWordBits`: a scalar moved into or out of a word, unchanged. */
	WordBits;

	/** `IrValueLaneReference`: a reference moved into or out of a value lane, unchanged. */
	LaneReference;

	/** `IrHlFrameStorage`: a call's result area in the frame, a store of a result into it, and a load back out. */
	ResultArea;

	AreaStore;
	AreaLoad;

	/** An array push: inline while the array has room, the native otherwise. */
	ArrayPush;

	/** A byte read or write: inline in range, the native otherwise. */
	BytesGet;

	BytesSet;

	/** A value array element's field read: dropped when unused beside another read, inline when it can be. */
	ValueArrayRead;

	/** A scalar write of a value array's element: inline when its slot is constant. */
	ValueArrayWrite;

	/** A value array element's check: dropped when a read of the element follows. */
	ValueArrayValidate;

	/** Any other function: called. */
	Plain;
}

/**
 * The lowering decisions both HashLink backends make the same way: the bytecode (`HlLower`) and the C of the AOT backend
 * (`CFunctionLower`). Each backend writes the decision in its own form; what is decided lives here once, so the two cannot
 * drift apart.
 */
class HlLoweringDecisions {
	/** The error a call of a Dynamic value that is not a function throws. */
	public static inline final CALL_ERROR = "Cannot call a non-function value";

	/**
	 * A payload-free enum in tag storage is its constructor's index plus this, so that 0 is null (`NULL_ENUM_TAG`). Whether a
	 * value is in tag storage is decided by its IR type (`isEnumTag`): in a release build a tag nothing boxes has the plain
	 * I32 runtime type.
	 */
	public static inline final ENUM_TAG_BIAS = 1;

	public static inline final NULL_ENUM_TAG = 0;

	/** Whether values of IR type `type` are enum tags (`ENUM_TAG_BIAS`). */
	/** The bytes of the result area row `row` makes, which its operand defines as a constant. */
	public static function resultAreaSize(body:IrBody, row:Int):Int {
		var size = body.definingRow(body.operand(row, 0));
		if (size < 0 || body.opcode(size) != IrOpcode.ConstInt || body.aux(size) <= 0)
			throw new InternalError("A result area's size must be a positive constant");
		return body.aux(size);
	}

	public static function isEnumTag(type:IrType):Bool
		return switch type {
			case EnumTag(_): true;
			default: false;
		};

	/**
	 * Whether `MakeEnum` row `row` makes a constructor without fields of an enum in boxed storage: it denotes one value, so it
	 * is made the first time it is evaluated and kept in a global, and every later evaluation is a global load.
	 */
	public static function isEnumConstant(body:IrBody, row:Int):Bool
		return body.operandCount(row) == 0 && !isEnumTag(body.valueType(body.output(row)));

	/**
	 * The value row `row` dereferences and checks for null first, or no value. A native field, enum or array load cannot turn
	 * a hardware fault into a Haxe exception, so the check is explicit and the active handler works on every thread; nor can
	 * an array runtime native, which reads its array in C (`IrReceiverCheck.readsArray`).
	 */
	public static function receiverOf(body:IrBody, row:Int):IrValueId
		return switch body.opcode(row) {
			case IrOpcode.Call if (body.operandCount(row) > 0
				&& compiler.ir.IrReceiverCheck.readsArray(body.symbol(row).name)):
				body.operand(row, 0);
			case IrOpcode.FieldGet, IrOpcode.FieldSet, IrOpcode.MethodCall, IrOpcode.InstanceClosure, IrOpcode.ArrayGet,
				IrOpcode.ArraySet, IrOpcode.SpanGet, IrOpcode.ArraySize, IrOpcode.IteratorNew, IrOpcode.IteratorHasNext,
				IrOpcode.IteratorNext,
				IrOpcode.EnumIndex, IrOpcode.EnumField:
				body.operand(row, 0);
			default: IrValueId.of(-1);
		};

	/**
	 * Whether row `row` boxes an array (`ToDyn`) only for the next row to cast it back to an array (`SafeCast`), as a coercion
	 * between array types does: HashLink arrays carry no element type, so the cast takes the array itself and the box is not
	 * made. `uses` counts the operands that read each value.
	 */
	public static function isArrayRecast(body:IrBody, row:Int, uses:Array<Int>):Bool {
		if (body.opcode(row) != IrOpcode.ToDyn)
			return false;
		var boxed = body.output(row), next = body.nextRow(row);
		return next >= 0 && body.opcode(next) == IrOpcode.SafeCast && (body.operand(next, 0):Int) == (boxed:Int)
			&& uses[boxed] == 1 && isArray(body.valueType(body.operand(row, 0)))
			&& isArray(body.valueType(body.output(next)));
	}

	static function isArray(type:IrType):Bool
		return switch type {
			case Array(_): true;
			default: false;
		};

	/** What a call of function `name`, which names `intrinsic` (`IrSymbol.intrinsic`), lowers to. */
	public static function classifyCall(name:String, intrinsic:IrIntrinsic):HlCallKind
		return switch intrinsic {
			case IrIntrinsic.ReceiverCheck: ReceiverCheck;
			case IrIntrinsic.ReferenceIdentity: ReferenceIdentity;
			case IrIntrinsic.ScalarWordPack, IrIntrinsic.ScalarWordUnpack: WordBits;
			case IrIntrinsic.LaneReferencePack, IrIntrinsic.LaneReferenceUnpack: LaneReference;
			case IrIntrinsic.ResultArea, IrIntrinsic.FrameBytes: ResultArea;
			case IrIntrinsic.AreaStore: AreaStore;
			case IrIntrinsic.AreaLoad: AreaLoad;
			case IrIntrinsic.NotIntrinsic, IrIntrinsic.WasmScalarReturn, IrIntrinsic.WasmScalarRethrow:
				classifyRuntimeCall(name);
		};

	/** What a call of `name`, a function or runtime native and no intrinsic, lowers to. */
	static function classifyRuntimeCall(name:String):HlCallKind
		return switch name {
			case compiler.ir.IrReceiverCheck.STRING_LENGTH: StringLength;
			case "__string_equal": StringEqual;
			case "__string_hash": StringHash;
			case "__string_char_code_at": StringCharCodeAt;
			case compiler.ir.passes.objects.IrClassTypeTests.CLASS_ID: ObjectClassId;
			case "__bytes_get": BytesGet;
			case "__bytes_try_set": BytesSet;
			case VALUE_ARRAY_VALIDATE: ValueArrayValidate;
			default:
				if (StringTools.startsWith(name, VALUE_ARRAY_READ))
					ValueArrayRead;
				else if (StringTools.startsWith(name, VALUE_ARRAY_WRITE))
					ValueArrayWrite;
				else if (isTypedPush(name))
					ArrayPush;
				else
					Plain;
		};

	/** Whether `name` is a typed array's push, which every kind has (`IrArrayNatives`). */
	public static function isTypedPush(name:String):Bool {
		var parts = IrArrayNatives.parse(name);
		return parts != null && parts.operation == "push";
	}

	/** The runtime's value array natives: the check of an element, and its scalar reads, `VALUE_ARRAY_READ` and a width. */
	public static inline final VALUE_ARRAY_VALIDATE = "__value_array_validate";

	public static inline final VALUE_ARRAY_READ_I32 = "__value_array_read_i32";

	/** `ClassId`: the fork's `std.class_id`, an object's dense class id read from its type. */
	public static inline final CLASS_ID = "__std_class_id";

	public static inline final VALUE_ARRAY_READ = "__value_array_read_";

	/** The runtime's writes of a value array's lanes, `VALUE_ARRAY_WRITE` and what they store. */
	public static inline final VALUE_ARRAY_WRITE = "__value_array_write_";

	/**
	 * Whether a scalar read of the same element as the read at `position`, whose value is used, is beside it, with nothing
	 * but constants and reads of that element between: that read checks the element (in range, present) as this one would.
	 */
	public static function usedReadNearby(body:IrBody, row:Int, uses:Array<Int>):Bool {
		return usedReadBeside(body, row, uses, true) || usedReadBeside(body, row, uses, false);
	}

	/** `usedReadNearby` on one side of `row`: the rows before it, or those after it. */
	static function usedReadBeside(body:IrBody, row:Int, uses:Array<Int>, before:Bool):Bool {
		var array = body.operand(row, 0),
			index = body.operand(row, 1),
			at = before ? body.previousRow(row) : body.nextRow(row);
		while (at >= 0) {
			switch body.opcode(at) {
				case IrOpcode.ConstInt, IrOpcode.ConstBool:
				case IrOpcode.Call if (StringTools.startsWith(body.symbol(at).name, VALUE_ARRAY_READ)
					&& body.operandCount(at) >= 2 && (body.operand(at, 0):Int) == (array:Int)
					&& (body.operand(at, 1):Int) == (index:Int)):
					if (uses[body.output(at)] > 0)
						return true;
				default:
					break;
			}
			at = before ? body.previousRow(at) : body.nextRow(at);
		}
		return false;
	}

	/**
	 * The runtime function that gives the element type a sized integer's arrays are allocated with (`arrays.c`), or null for
	 * any other type: a bytecode type cannot name it, as HashLink has no signed 8- or 16-bit or unsigned 32- or 64-bit type.
	 */
	public static function sizedElementTypeNative(type:IrType):Null<String>
		return switch type {
			case I8, U8, I16, U16, U32, U64: "__array_element_type_" + IrArrayNatives.kindOf(type);
			default: null;
		};

	/**
	 * The element of the arrays an array type holds when its storage records their element type (ADR 0034): every array of
	 * arrays but one of `Array<Dynamic>` (or of shared references, a Dynamic at run time), whose storage holds arrays of any
	 * element type. Null for any other type.
	 */
	public static function nestedArrayElement(type:IrType):Null<IrType>
		return switch type {
			case Array(Dyn | SharedRef): null;
			case Array(element): element;
			default: null;
		};

	/** The runtime native giving the element type of storage that holds arrays of an element type (`arrays.c`). */
	public static inline final ARRAY_TYPE_OF = "__array_type_of";

	/**
	 * The `IrType` of a lazy `$shared` global created inside function lowering (`HlLower.internGlobalSlot`), or null for
	 * declared globals, type-owned globals, and section-local method slots.
	 */
	public static function lazySharedGlobalType(name:String):Null<IrType> {
		if (StringTools.startsWith(name, ARRAY_TYPE_OF + ":")
			|| StringTools.startsWith(name, "__array_element_type_")
			|| name == VALUE_ARRAY_HEADER_TYPE
			|| name == VALUE_ARRAY_FORWARD_TYPE)
			return IrType.TypeRef;
		return null;
	}

	/** Globals created on demand by lowering, including enum constants owned by the enum's declaring section. */
	public static function lazyGlobalType(name:String):Null<IrType> {
		var prefix = compiler.backend.hl.incremental.HlSymbolTable.ENUM_CONSTANT_PREFIX;
		if (StringTools.startsWith(name, prefix))
			return IrType.Enum(SymbolTable.intern(name.substring(prefix.length, name.lastIndexOf(":"))));
		return lazySharedGlobalType(name);
	}

	/** The runtime's type of a value array header, which a forwarding header does not have (`value_arrays.c`). */
	public static inline final VALUE_ARRAY_HEADER_TYPE = "__value_array_header_type";

	public static inline final VALUE_ARRAY_FORWARD_TYPE = "__value_array_forward_type";

	/** Where a value array keeps its scalar stride in bits, and an array its size and data; `value_arrays.c` asserts them. */
	public static inline final VALUE_ARRAY_STRIDE_OFFSET = 88;

	public static inline final ARRAY_SIZE_OFFSET = 16;

	/** Where a value array keeps its validity lane (`value_arrays.c` asserts it). */
	public static inline final VALUE_ARRAY_VALIDITY_OFFSET = 104;
	public static inline final ARRAY_DATA_OFFSET = 24;

	/**
	 * Where a managed Bytes object (`hx_bytes` in the runtime's `runtime.h`) holds its data pointer: the word after its
	 * header, as a String holds its characters. A direct C call passes that word for a Bytes argument.
	 */
	public static inline final BYTES_DATA_OFFSET = 8;

	/** The type word at the start of an array's storage. */
	public static inline final LANE_HEADER_BYTES = 8;

	/** How far back from a call its constant arguments are looked for; the IR emits them right before it. */
	public static inline final CONSTANT_LOOKBACK = 8;

	/** The Int or Bool constant (a Bool as 0 or 1) `value` is, when its definition is just before `index`; else -1. */
	static function constantBefore(body:IrBody, row:Int, value:IrValueId):Int {
		var position = body.previousRow(row), remaining = CONSTANT_LOOKBACK;
		while (position >= 0 && remaining > 0) {
			if ((body.output(position):Int) == (value:Int))
				switch body.opcode(position) {
					case IrOpcode.ConstInt:
						return body.aux(position);
					case IrOpcode.ConstBool:
						return body.aux(position) == 1 ? 1 : 0;
					default:
				}
			position = body.previousRow(position);
			remaining--;
		}
		return -1;
	}

	/** Whether a value array of `array`'s type is read inline (`hasValidity` tells how). */
	public static function readsInline(array:IrType):Bool
		return switch array {
			case Array(EnumTag(_)), Array(Enum(_)), Array(Nullable(Obj(_))), Array(Obj(_)): true;
			default: false;
		};

	/**
	 * Whether a value array of `array`'s type keeps a presence bit per element (`IrValueArrayLayout`): arrays of non-null
	 * structs do; enums (their null is tag zero) and nullable structs do not.
	 */
	public static function hasValidity(array:IrType):Bool
		return switch array {
			case Array(Obj(_)): true;
			default: false;
		};

	/**
	 * The slot `__value_array_read_i32` at `index` of `instructions` reads, as constants, when it is read inline
	 * (`lowerValueArrayRead`); null otherwise.
	 */
	public static function inlineValueArraySlot(body:IrBody, row:Int):Null<InlineValueSlot> {
		if (body.operandCount(row) != 5 || !readsInline(body.valueType(body.operand(row, 0))))
			return null;
		var offset = constantBefore(body, row, body.operand(row, 2)),
			width = constantBefore(body, row, body.operand(row, 3)),
			signed = constantBefore(body, row, body.operand(row, 4));
		return offset >= 0 && offset % 8 == 0 && signed >= 0 && (width == 8 || width == 16 || width == 32)
			? {offset: offset, width: width, signed: signed == 1} : null;
	}

	/**
	 * The slot a value array write at `row` stores a scalar in, when it is written inline (`HlLower.lowerValueArrayWrite`): a
	 * number or a Bool at a constant offset. Null otherwise, for the writes of pointers, types and references, and for other calls.
	 */
	public static function inlineValueArrayStore(body:IrBody, row:Int):Null<InlineValueSlot> {
		var name = body.symbol(row).name;
		if (!StringTools.startsWith(name, VALUE_ARRAY_WRITE) || body.operandCount(row) < 4
			|| !readsInline(body.valueType(body.operand(row, 0))))
			return null;
		var offset = constantBefore(body, row, body.operand(row, 2)),
			width = switch name.substring(VALUE_ARRAY_WRITE.length) {
				case "i32" | "i64": constantBefore(body, row, body.operand(row, 3));
				case "f32": 32;
				case "f64": 64;
				case "bool": 8;
				default: -1;
			};
		// An Int64 slot is a whole word: a narrower store of one would truncate.
		if (width == 64 ? name == VALUE_ARRAY_WRITE + "i32" : name == VALUE_ARRAY_WRITE + "i64")
			return null;
		return offset >= 0 && offset % 8 == 0 && (width == 8 || width == 16 || width == 32 || width == 64)
			? {offset: offset, width: width, signed: false} : null;
	}

	/**
	 * Whether the first instruction from `start` on that is not a constant reads a scalar of the element `validate` checks.
	 * The HashLink runtime's scalar reads validate their element as `__value_array_validate` does, with the same errors, so
	 * a validation right before one adds nothing: a payload-free enum element is read as exactly that pair.
	 */
	public static function scalarReadFollows(body:IrBody, row:Int):Bool {
		if (body.operandCount(row) != 2)
			return false;
		var array = body.operand(row, 0), index = body.operand(row, 1), position = body.nextRow(row);
		while (position >= 0) {
			switch body.opcode(position) {
				case IrOpcode.ConstInt, IrOpcode.ConstBool:
				case IrOpcode.Call:
					return StringTools.startsWith(body.symbol(position).name, "__value_array_read_")
						&& body.operandCount(position) >= 2 && (body.operand(position, 0):Int) == (array:Int)
						&& (body.operand(position, 1):Int) == (index:Int);
				default:
					return false;
			}
			position = body.nextRow(position);
		}
		return false;
	}

	/** The native an iterator's `next` calls for elements of type `element`, and what it returns. */
	public static function iteratorNextNative(element:IrType):{name:String, result:IrType} return switch element {
		case F64: {name: "__iterator_next_f64", result: IrType.F64};
		case I32: {name: "__iterator_next_i32", result: IrType.I32};
		default: {name: "__iterator_next", result: IrType.Dyn};
	};

	/**
	 * What starts the library of a native that is a plain C function: the VM resolves the function's own symbol in the library
	 * and calls it with the type the native table gives it (`HL_PLAIN_C_LIBRARY` in the VM's `hlmodule.h`).
	 */
	public static inline final PLAIN_C_LIBRARY = "!";

	/** The native that puts a thread in or out of the GC's blocking mode, which a direct C call runs in. */
	public static inline final BLOCKING_NATIVE = "__c_native_blocking";

	/**
	 * How ordinary C function `native` is called directly, or null when the runtime's dispatch calls it: directly when every
	 * argument and the result is a scalar or a raw pointer passed as it is, or a managed Bytes object passed as its data
	 * pointer (a record, a span or an out-pointer, whatever its mode), so the call needs no conversion and no box.
	 */
	public static function directCNative(native:IrCNative):Null<DirectCNative> {
		var signature = native.signature, separator = signature.indexOf(">");
		// A record by value (`{`) or a calling convention of its own (`@`) stays with the dispatch.
		if (separator < 0 || signature.indexOf("{") >= 0 || signature.indexOf("@") >= 0)
			return null;
		var argumentText = signature.substring(0, separator),
			codes:Array<CValueCode> = [];
		if (argumentText != "")
			for (part in argumentText.split(",")) {
				var code = Std.parseInt(part);
				if (code == null)
					return null;
				codes.push(code);
			}
		if (codes.length != native.arguments.length)
			return null;
		for (index in 0...codes.length)
			if (!directMode(native.argumentModes[index], native.arguments[index])
				|| !directValue(codes[index], native.arguments[index]))
				return null;
		var result:Null<Int> = Std.parseInt(signature.substr(separator + 1));
		if (result == null)
			return null;
		// A Bytes result is made from the returned pointer, its length and its ownership: the dispatch's work, until the projection
		// does it.
		if (result == CValueCode.Void ?!native.result.match(IrType.Void):isManagedBytes(native.result)
			|| !directValue(result, native.result))
			return null;
		return {arguments: codes, result: result};
	}

	/** Whether a value of IR type `type` passes as C value `code` with no conversion beyond a width or a float precision. */
	static function directValue(code:CValueCode, type:IrType):Bool
		return switch type {
			case IrType.I32: switch code {
					case CValueCode.I8 | CValueCode.U8 | CValueCode.I16 | CValueCode.U16 | CValueCode.I32
						| CValueCode.U32: true;
					case _: false;
				};
			// An HXI `bool32`.
			case IrType.Bool: code == CValueCode.U32;
			case IrType.I64: code == CValueCode.I64 || code == CValueCode.U64;
			case IrType.F32: code == CValueCode.F32;
			case IrType.F64: code == CValueCode.F32 || code == CValueCode.F64;
			case IrType.RawPtr: code == CValueCode.Pointer;
			// Its data pointer, or null for a null Bytes (`isManagedBytes`).
			case IrType.ManagedBytes: code == CValueCode.Pointer;
			case IrType.Abstract(sym) if (sym == compiler.ir.IrTypeTools.HX_BYTES): code == CValueCode.Pointer;
			case _: false;
		};

	/**
	 * Whether an argument in `mode` passes as it is: any value, and a managed Bytes object in every mode that hands C its data
	 * (a span, a record or an out-pointer); its checks are the projection's, made before the call. A record by value
	 * (`FixedValue`) is not a pointer.
	 */
	static function directMode(mode:IrCNativeArgumentMode, type:IrType):Bool
		return switch mode {
			case Value: true;
			case FixedValue(_, _, _): false;
			case _: isManagedBytes(type);
		};

	/** Whether a direct C call passes a value of IR type `type` as the data pointer of a managed Bytes object. */
	public static function isManagedBytes(type:IrType):Bool
		return switch type {
			case IrType.ManagedBytes: true;
			case IrType.Abstract(sym) if (sym == compiler.ir.IrTypeTools.HX_BYTES): true;
			case _: false;
		};

	/**
	 * The type a direct C call passes or returns C value `code` as: a narrow integer as I32, extended by the caller, as the
	 * upper bits of a narrow value in a register are not defined.
	 */
	public static function directCType(code:CValueCode):IrType
		return switch code {
			case CValueCode.Void: IrType.Void;
			case CValueCode.I64 | CValueCode.U64: IrType.I64;
			case CValueCode.F32: IrType.F32;
			case CValueCode.F64: IrType.F64;
			case CValueCode.Pointer: IrType.RawPtr;
			case _: IrType.I32;
		};

	/**
	 * Whether ordinary C function `native` can be a function value: one called directly whose values need no conversion, so a
	 * closure of its native table entry, called as any typed closure, calls it as C does. A call through the closure does not
	 * enter the GC's blocking mode.
	 */
	public static function cNativeValue(native:IrCNative):Bool {
		var direct = directCNative(native);
		if (direct == null)
			return false;
		for (index in 0...direct.arguments.length)
			if (!exactDirectValue(direct.arguments[index], native.arguments[index]))
				return false;
		return direct.result == CValueCode.Void || exactDirectValue(direct.result, native.result);
	}

	static function exactDirectValue(code:CValueCode, type:IrType):Bool
		return switch [code, type] {
			case [CValueCode.I32 | CValueCode.U32, IrType.I32], [CValueCode.I64 | CValueCode.U64, IrType.I64],
				[CValueCode.F32, IrType.F32], [CValueCode.F64, IrType.F64], [CValueCode.Pointer, IrType.RawPtr]: true;
			case _: false;
		};

	/** The native table's entry for ordinary C function `native`, called directly as `direct`. */
	public static function directCNativeEntry(native:IrCNative, direct:DirectCNative):IrNative
		return {
			name: native.name,
			library: PLAIN_C_LIBRARY + native.library,
			symbol: native.symbol,
			arguments: [for (code in direct.arguments) directCType(code)],
			result: directCType(direct.result)
		};

	/**
	 * How a call of ordinary C function `native` with `argumentCount` arguments goes through the runtime's dispatch: the invoke
	 * native, the strings (library, symbol, signature, then for a pointer result its ownership, release and length) and the
	 * nullable flag, which go before the boxed arguments with the flag last, the type the invoker returns, and whether
	 * that is cast to the result. Both HashLink backends call it so.
	 */
	public static function cNativeInvocation(native:IrCNative, argumentCount:Int):{
		invoker:String,
		strings:Array<String>,
		nullable:Null<Bool>,
		result:IrType,
		castsResult:Bool,
		isVoid:Bool
	} {
		var functionName = native.name;
		for (type in native.arguments)
			if (unsupportedCDispatchArgument(type))
				throw new InternalError('Ordinary C function "$functionName" uses an unsupported executable argument type $type');
		var isVoid = switch (native.result) {
			case Void: true;
			default: false;
		};
		if (!isVoid && unsupportedCDispatchResult(native.result))
			throw new InternalError('Ordinary C function "$functionName" uses an unsupported executable result type ${native.result}');
		var strings = [native.library, native.symbol, native.signature];
		var pointerResult = isNativePointer(native.result),
			bytesResult = isManagedPointerBytes(native),
			aggregateResult = isAggregateResult(native),
			utf8Result = isUtf8Result(native);
		var nullable:Null<Bool> = null;
		if (pointerResult || bytesResult || utf8Result) {
			strings.push(native.pointerOwnership);
			strings.push(native.pointerRelease == null ? "" : native.pointerRelease);
			// A bytes result is one with a length (`isManagedPointerBytes`).
			var length = native.pointerLength;
			if (bytesResult && length != null)
				strings.push(length);
			nullable = native.pointerNullable;
		}
		return {
			invoker: pointerResult ? '__c_native_pointer_invoke_${argumentCount}' : bytesResult
				? '__c_native_bytes_invoke_${argumentCount}' : aggregateResult
				? '__c_native_aggregate_invoke_${argumentCount}' : utf8Result
				? '__c_native_utf8_invoke_${argumentCount}' : '__c_native_invoke_${argumentCount}',
			strings: strings,
			nullable: nullable,
			result: pointerResult
				? IrType.Abstract(compiler.ir.IrTypeTools.NATIVE_POINTER) : (bytesResult || aggregateResult)
				? IrType.ManagedBytes : utf8Result ? IrType.Bytes : IrType.Dyn,
			castsResult: !(pointerResult || bytesResult || aggregateResult || utf8Result),
			isVoid: isVoid
		};
	}

	static function unsupportedCDispatchArgument(type:IrType):Bool
		return switch type {
			case I32, I64, IrType.Bool, F32, F64, IrType.Bytes, IrType.RawPtr, IrType.ManagedBytes: false;
			case IrType.Abstract(sym) if (sym == compiler.ir.IrTypeTools.HX_BYTES
				|| sym == compiler.ir.IrTypeTools.NATIVE_POINTER
				|| sym == compiler.ir.IrTypeTools.NATIVE_CALLBACK): false;
			default: true;
		};

	static function unsupportedCDispatchResult(type:IrType):Bool
		return switch type {
			case I32, I64, IrType.Bool, F32, F64, IrType.Bytes, IrType.RawPtr, IrType.ManagedBytes: false;
			case IrType.Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER
				|| sym == compiler.ir.IrTypeTools.HX_BYTES): false;
			default: true;
		};

	public static function isNativePointer(type:IrType):Bool
		return switch type {
			case IrType.Abstract(sym) if (sym == compiler.ir.IrTypeTools.NATIVE_POINTER): true;
			case _: false;
		};

	public static function isManagedPointerBytes(native:IrCNative):Bool
		return native.pointerLength != null && switch native.result {
			case IrType.ManagedBytes: true;
			case IrType.Abstract(sym) if (sym == compiler.ir.IrTypeTools.HX_BYTES): true;
			case _: false;
		};

	public static function isAggregateResult(native:IrCNative):Bool
		return native.pointerLength == null && switch (native.result) {
			case IrType.ManagedBytes: true;
			case IrType.Abstract(sym) if (sym == compiler.ir.IrTypeTools.HX_BYTES): true;
			case _: false;
		};

	public static function isUtf8Result(native:IrCNative):Bool {
		var separator = native.signature.indexOf(">");
		if (separator < 0)
			return false;
		var result = native.signature.substr(separator + 1);
		return StringTools.startsWith(result, "13") || StringTools.startsWith(result, "14");
	}
}

/** The symbols of the value array accesses either backend may lower inline, to tell them from other calls by id. */
class ValueArrayAccessSymbols {
	final read:Int;
	final writes:Array<Int>;

	public function new() {
		read = compiler.ir.IrSymbol.of(HlLoweringDecisions.VALUE_ARRAY_READ_I32).id;
		writes = [for (scalar in ["i32", "i64", "f32", "f64", "bool"])
			compiler.ir.IrSymbol.of(HlLoweringDecisions.VALUE_ARRAY_WRITE + scalar).id];
	}

	/** Whether the call at `row` is lowered inline, so its array needs a view (`HlLower.valueArrayView`). */
	public function isInline(body:IrBody, row:Int):Bool {
		var symbol = body.aux(row);
		return symbol == read ? HlLoweringDecisions.inlineValueArraySlot(body, row) != null
			: writes.contains(symbol) && HlLoweringDecisions.inlineValueArrayStore(body, row) != null;
	}
}

/** A value array scalar slot read or written inline: its bit offset in the element, its width in bits and whether it is signed. */
typedef InlineValueSlot = {
	final offset:Int;
	final width:Int;
	final signed:Bool;
}
