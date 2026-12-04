package compiler.ir.model;

/**
 * The operation of an `IrBody` row: one per `IrInstruction` kind, one per `IrIntrinsic` operation, and one per `IrTerminator`
 * kind, which come last so a row is a terminator when its opcode is at least `Unreachable`. What each row's auxiliary field holds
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
	var Unreachable = 73;
	var Return = 74;
	var Throw = 75;
	var Rethrow = 76;
	var Jump = 77;
	var Branch = 78;
	var Switch = 79;

	/** How many opcodes there are: every opcode is below it, so it sizes a table indexed by opcode. */
	public static inline final COUNT = 80;

	public inline function isTerminator():Bool
		return this >= (Unreachable:Int);
}
