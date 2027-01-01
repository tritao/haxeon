package compiler.ir;

/**
 * The operation of an `IrBody` row: one per operation, and the terminators,
 * which come last so a row is a terminator when its opcode is at least `Unreachable`. What each row's auxiliary field holds
 * is listed at `IrBody`.
 */
enum abstract IrOpcode(Int) from Int to Int {
	var Phi = 0;
	var ConstVoid = 1;
	var ConstInt = 2;
	var ConstFloat = 3;
	var ConstString = 4;
	var StaticDataAddress = 5;
	var PointerOffset = 6;
	var MemoryLoad = 7;
	var MemoryStore = 8;
	var ConstBool = 9;
	var ConstNull = 10;
	var TypeValue = 11;
	var ToDyn = 12;
	var IntToFloat = 13;
	var IntToInt64 = 14;
	var Int64ToInt = 15;
	var Int64ToFloat = 16;
	var FloatToInt = 17;
	var FloatToFloat = 18;
	var SafeCast = 19;
	var BeginTry = 20;
	var EndTry = 21;
	var Catch = 22;
	var GlobalGet = 23;
	var GlobalSet = 24;
	var Add = 25;
	var Sub = 26;
	var Mul = 27;
	var Div = 28;
	var Mod = 29;
	var BitAnd = 30;
	var BitXor = 31;
	var BitOr = 32;
	var ShiftLeft = 33;
	var ShiftRight = 34;
	var UnsignedShiftRight = 35;
	var Less = 36;
	var LessEqual = 37;
	var Equal = 38;
	var Call = 39;
	var CNativeCall = 40;
	var StaticClosure = 41;
	var InstanceClosure = 42;
	var CallClosure = 43;
	var ToVirtual = 44;
	var Upcast = 45;
	var ClassId = 46;

	/**
	 * Operand 0, a reference, as an object of exactly the output's class, unchecked: valid only where a dominating exact-class test
	 * (`IrExactTypeFacts`) holds for the operand and that class, which the verifier requires. The narrowing counterpart of `Upcast`.
	 */
	var ExactCast = 47;
	var MethodCall = 48;
	var NewObject = 49;
	var ValueInit = 50;
	var FieldGet = 51;
	var FieldSet = 52;
	var ArrayGet = 53;
	var ArraySet = 54;
	var ArraySize = 55;
	var IteratorNew = 56;
	var IteratorHasNext = 57;
	var IteratorNext = 58;
	var MakeEnum = 59;
	var EnumIndex = 60;
	var EnumField = 61;
	var TypeDescriptor = 62;
	var UnsignedLess = 63;
	var UnsignedLessEqual = 64;
	var UnsignedDiv = 65;
	var UnsignedMod = 66;
	var UnsignedToFloat = 67;

	/**
	 * Element `index` of a `runtime.memory.Span`: its base read at `index` times the size, after an unsigned check of `index`
	 * against its length that raises as an array read does. Operands span, index; aux as `MemoryLoad`'s.
	 */
	var SpanGet = 68;

	/**
	 * A 64-bit integer constant beyond Int's range (`TInt64Literal`): its high and low 32 bits, a run of two in the int pool.
	 * A constant within the range is a `ConstInt` of type I64.
	 */
	var ConstInt64 = 69;

	/**
	 * Field aux (a symbol, as `FieldGet`'s) of a structure value (`Structure(S)`, docs/design/STRUCTURE_VALUES.md): the field as
	 * the shape `S` declares it, of whatever object the value holds. It reads nothing else and throws on a null object or a value
	 * that is not of the field's type. It stays one row until `IrStructureAccess` expands it while types are still logical:
	 * the exact record of `S` reads its field in place, any other object by name.
	 */
	var StructureGet = 70;

	/** Field aux of a structure value set to operand 1, as `StructureGet` reads it. */
	var StructureSet = 71;

	/** Whether operand 0 is a plain object whose class is exactly the `TypeRef` in operand 1 (`Bool`). */
	var ExactTypeTest = 72;

	/**
	 * Operand 0, a reference or enum tag, checked against null: traps with a null access if null, otherwise a no-op.
	 * Output is none (`Void`); aux is `0` (`Plain`).
	 */
	var NullCheck = 73;

	/** Allocates a fresh non-null array of the output's `Array(element)` type with `length` (operand 0 : I32) zero/null elements. */
	var NewArray = 74;

	/** Branchless selection: `[cond : Bool, whenTrue : T, whenFalse : T] -> T`, pure and non-trapping. */
	var Select = 75;

	/** Pure IEEE-754 floating-point unary operation (`IrFloatUnaryOp` in aux): `[value : F64 | F32] -> same float type`. */
	var FloatUnary = 76;

	/** Pointer/object identity equality: `[left : ref, right : ref] -> Bool`. Pure, commutative, non-trapping. */
	var RefEqual = 77;

	/** Same-width bit-pattern reinterpretation between scalar/storage types: `[value : T1] -> T2`. Pure, non-trapping. */
	var BitCast = 78;

	/** UTF-8 byte length of a string: `[str : Bytes] -> I32`. Pure, non-trapping; returns 0 on null. */
	var StringLength = 79;

	/** UTF-8 byte read of a string at byte offset: `[str : Bytes, index : I32] -> I32`. `aux` bit 0 = `UNCHECKED_AUX`. */
	var StringByteAt = 80;

	var Unreachable = 81;
	var Return = 82;
	var Throw = 83;
	var Rethrow = 84;
	var Jump = 85;
	var Branch = 86;
	var Switch = 87;

	/** How many opcodes there are: every opcode is below it, so it sizes a table indexed by opcode. */
	public static inline final COUNT = 88;

	/**
	 * The word of an opcode set (`IrBody.mayContain`) that holds this opcode: a set is exact, one bit per opcode in three words,
	 * as one word let `Branch`, in every function, stand for opcodes 32 apart.
	 */
	public inline function setWord():Int
		return this >> 5;

	/** This opcode's bit in its word of an opcode set (`setWord`). */
	public inline function setBit():Int
		return 1 << (this & 31);

	/** The opcode's name, as it is declared: for text forms of bodies (`IrBodyText`) and messages. */
	public inline function name():String
		return NAMES[this];

	static final NAMES = [
		"Phi",
		"ConstVoid",
		"ConstInt",
		"ConstFloat",
		"ConstString",
		"StaticDataAddress",
		"PointerOffset",
		"MemoryLoad",
		"MemoryStore",
		"ConstBool",
		"ConstNull",
		"TypeValue",
		"ToDyn",
		"IntToFloat",
		"IntToInt64",
		"Int64ToInt",
		"Int64ToFloat",
		"FloatToInt",
		"FloatToFloat",
		"SafeCast",
		"BeginTry",
		"EndTry",
		"Catch",
		"GlobalGet",
		"GlobalSet",
		"Add",
		"Sub",
		"Mul",
		"Div",
		"Mod",
		"BitAnd",
		"BitXor",
		"BitOr",
		"ShiftLeft",
		"ShiftRight",
		"UnsignedShiftRight",
		"Less",
		"LessEqual",
		"Equal",
		"Call",
		"CNativeCall",
		"StaticClosure",
		"InstanceClosure",
		"CallClosure",
		"ToVirtual",
		"Upcast",
		"ClassId",
		"ExactCast",
		"MethodCall",
		"NewObject",
		"ValueInit",
		"FieldGet",
		"FieldSet",
		"ArrayGet",
		"ArraySet",
		"ArraySize",
		"IteratorNew",
		"IteratorHasNext",
		"IteratorNext",
		"MakeEnum",
		"EnumIndex",
		"EnumField",
		"TypeDescriptor",
		"UnsignedLess",
		"UnsignedLessEqual",
		"UnsignedDiv",
		"UnsignedMod",
		"UnsignedToFloat",
		"SpanGet",
		"ConstInt64",
		"StructureGet",
		"StructureSet",
		"ExactTypeTest",
		"NullCheck",
		"NewArray",
		"Select",
		"FloatUnary",
		"RefEqual",
		"BitCast",
		"StringLength",
		"StringByteAt",
		"Unreachable",
		"Return",
		"Throw",
		"Rethrow",
		"Jump",
		"Branch",
		"Switch"
	];

	public inline function isTerminator():Bool
		return this >= (Unreachable:Int);

	/** What the auxiliary field of a row with this opcode holds (`IrBody`): the one declaration copying and encoding rows read. */
	public function aux():IrAux {
		var opcode:IrOpcode = this;
		return switch opcode {
			case IrOpcode.ConstFloat: FloatIndex;
			case IrOpcode.ConstString: StringIndex;
			case IrOpcode.TypeValue: TypeId;
			case IrOpcode.Call, IrOpcode.CNativeCall, IrOpcode.StaticClosure, IrOpcode.InstanceClosure,
				IrOpcode.GlobalGet,
				IrOpcode.GlobalSet, IrOpcode.TypeDescriptor, IrOpcode.NewObject, IrOpcode.FieldGet,
				IrOpcode.FieldSet: SymbolId;
			case IrOpcode.StructureGet, IrOpcode.StructureSet: SymbolPair;
			case IrOpcode.MethodCall: SymbolFlag;
			case IrOpcode.MakeEnum: SymbolRun;
			case IrOpcode.Phi, IrOpcode.StaticDataAddress, IrOpcode.ConstInt64, IrOpcode.BeginTry, IrOpcode.EndTry,
				IrOpcode.EnumField,
				IrOpcode.Branch, IrOpcode.Switch: IntRun;
			default: Plain;
		};
	}
}

/** What a row's auxiliary field holds, by opcode (`IrOpcode.aux`); a run's length is `IrBody.runLength`. */
enum abstract IrAux(Int) {
	/** A constant (a number, a size, a flag), a block (`Jump`), or nothing. */
	var Plain;

	/** An index into the float pool. */
	var FloatIndex;

	/** An index into the string pool. */
	var StringIndex;

	/** A type id (`IrTypeIds`). */
	var TypeId;

	/** A symbol id (`IrSymbol`). */
	var SymbolId;

	/** A symbol id shifted left by one over a flag (`MethodCall`'s terminal receiver). */
	var SymbolFlag;

	/** The start of a run of plain integers (blocks, counts, bytes, flags) in the int pool. */
	var IntRun;

	/** The start of a run in the int pool whose first entry is a symbol id (`MakeEnum`). */
	var SymbolRun;

	/** The start of a two-entry run of symbol ids in the int pool (`StructureGet`, `StructureSet`). */
	var SymbolPair;
}

/** Pure IEEE-754 floating-point unary operation held in the auxiliary field of `IrOpcode.FloatUnary`. */
enum abstract IrFloatUnaryOp(Int) from Int to Int {
	var Sqrt = 0;
	var Abs = 1;
	var Floor = 2;
	var Ceil = 3;
	var Trunc = 4;
	var Nearest = 5;

	public function name():String
		return switch this {
			case Sqrt: "sqrt";
			case Abs: "abs";
			case Floor: "floor";
			case Ceil: "ceil";
			case Trunc: "trunc";
			case Nearest: "nearest";
			default: "unknown";
		};

	public static function isValid(value:Int):Bool
		return value >= Sqrt && value <= Nearest;
}
