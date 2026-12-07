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
	var MethodCall = 47;
	var NewObject = 48;
	var ValueInit = 49;
	var FieldGet = 50;
	var FieldSet = 51;
	var ArrayGet = 52;
	var ArraySet = 53;
	var ArraySize = 54;
	var IteratorNew = 55;
	var IteratorHasNext = 56;
	var IteratorNext = 57;
	var MakeEnum = 58;
	var EnumIndex = 59;
	var EnumField = 60;
	var EnumDynamicBox = 61;
	var EnumDynamicView = 62;
	var EnumTagBox = 63;
	var EnumTagUnbox = 64;
	var InlineEnumBox = 65;
	var InlineEnumUnbox = 66;
	var TypeDescriptor = 67;
	var UnsignedLess = 68;
	var UnsignedLessEqual = 69;
	var UnsignedDiv = 70;
	var UnsignedMod = 71;
	var UnsignedToFloat = 72;

	/**
	 * Element `index` of a `runtime.memory.Span`: its base read at `index` times the size, after an unsigned check of `index`
	 * against its length that raises as an array read does. Operands span, index; aux as `MemoryLoad`'s.
	 */
	var SpanGet = 73;

	var Unreachable = 74;
	var Return = 75;
	var Throw = 76;
	var Rethrow = 77;
	var Jump = 78;
	var Branch = 79;
	var Switch = 80;

	/** How many opcodes there are: every opcode is below it, so it sizes a table indexed by opcode. */
	public static inline final COUNT = 81;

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
			case IrOpcode.Phi, IrOpcode.StaticDataAddress, IrOpcode.BeginTry, IrOpcode.EndTry, IrOpcode.EnumField,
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
