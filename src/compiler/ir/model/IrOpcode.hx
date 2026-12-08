package compiler.ir.model;

/**
 * The operation of an `IrBody` row: one per operation, one per `IrIntrinsic` operation, and the terminators,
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
	var EnumDynamicBox = 62;
	var EnumDynamicView = 63;
	var EnumTagBox = 64;
	var EnumTagUnbox = 65;
	var InlineEnumBox = 66;
	var InlineEnumUnbox = 67;
	var TypeDescriptor = 68;
	var UnsignedLess = 69;
	var UnsignedLessEqual = 70;
	var UnsignedDiv = 71;
	var UnsignedMod = 72;
	var UnsignedToFloat = 73;

	/**
	 * Element `index` of a `runtime.memory.Span`: its base read at `index` times the size, after an unsigned check of `index`
	 * against its length that raises as an array read does. Operands span, index; aux as `MemoryLoad`'s.
	 */
	var SpanGet = 74;

	/**
	 * A 64-bit integer constant beyond Int's range (`TInt64Literal`): its high and low 32 bits, a run of two in the int pool.
	 * A constant within the range is a `ConstInt` of type I64.
	 */
	var ConstInt64 = 75;

	var Unreachable = 76;
	var Return = 77;
	var Throw = 78;
	var Rethrow = 79;
	var Jump = 80;
	var Branch = 81;
	var Switch = 82;

	/** How many opcodes there are: every opcode is below it, so it sizes a table indexed by opcode. */
	public static inline final COUNT = 83;

	/**
	 * This opcode's bit in an opcode set (`IrBody.mayContain`): one word, so opcodes 32 apart share a bit, and a set bit says only
	 * that the set may hold any opcode of its residue.
	 */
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
		"EnumDynamicBox",
		"EnumDynamicView",
		"EnumTagBox",
		"EnumTagUnbox",
		"InlineEnumBox",
		"InlineEnumUnbox",
		"TypeDescriptor",
		"UnsignedLess",
		"UnsignedLessEqual",
		"UnsignedDiv",
		"UnsignedMod",
		"UnsignedToFloat",
		"SpanGet",
		"ConstInt64",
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
			case IrOpcode.TypeValue, IrOpcode.EnumDynamicBox, IrOpcode.EnumDynamicView, IrOpcode.EnumTagBox,
				IrOpcode.EnumTagUnbox, IrOpcode.InlineEnumBox, IrOpcode.InlineEnumUnbox: TypeId;
			case IrOpcode.Call, IrOpcode.CNativeCall, IrOpcode.StaticClosure, IrOpcode.InstanceClosure,
				IrOpcode.GlobalGet,
				IrOpcode.GlobalSet, IrOpcode.TypeDescriptor, IrOpcode.NewObject, IrOpcode.FieldGet,
				IrOpcode.FieldSet: SymbolId;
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
}
