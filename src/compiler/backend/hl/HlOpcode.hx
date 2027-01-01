package compiler.backend.hl;

/** Opcode numbers are ABI: their order follows HashLink's src/opcodes.h. */
enum abstract HlOpcode(Int) from Int to Int {
	var Mov = 0;
	var Int = 1;
	var Float = 2;
	var Bool = 3;
	var String = 5;
	var Null = 6;
	var Add = 7;
	var Sub = 8;
	var Mul = 9;
	var SDiv = 10;
	var UDiv = 11;
	var SMod = 12;
	var UMod = 13;
	var Shl = 14;
	var SShr = 15;
	var UShr = 16;
	var And = 17;
	var Or = 18;
	var Xor = 19;
	var Neg = 20;
	var Not = 21;
	var Incr = 22;
	var Decr = 23;
	var Label = 66;
	var Call0 = 24;
	var Call1 = 25;
	var Call2 = 26;
	var Call3 = 27;
	var Call4 = 28;
	var CallN = 29;
	var CallMethod = 30;
	var CallThis = 31;
	var CallClosure = 32;
	var StaticClosure = 33;
	var InstanceClosure = 34;
	var GetGlobal = 36;
	var SetGlobal = 37;
	var Field = 38;
	var SetField = 39;
	var GetThis = 40;
	var SetThis = 41;
	var GetArray = 77;
	var GetI8 = 74;
	var GetI16 = 75;
	var GetMem = 76;
	var SetArray = 81;
	var SetI8 = 78;
	var SetI16 = 79;
	var SetMem = 80;
	var New = 82;
	var ArraySize = 83;
	var RefData = 96;
	var Type = 84;
	var GetType = 85;
	var GetTID = 86;
	var MakeEnum = 90;
	var EnumIndex = 92;
	var EnumField = 93;
	var JTrue = 44;
	var JFalse = 45;
	var JSGte = 49;
	var JSGt = 50;
	var JNotNull = 47;
	var JNotLt = 54;
	var JNotGte = 55;
	var JNotEq = 57;
	var JNull = 46;
	var JSLt = 48;
	var JSLte = 51;
	var JULt = 52;
	var JUGte = 53;
	var Switch = 70;
	var JEq = 56;
	var JAlways = 58;
	var Ret = 67;
	var ToDyn = 59;
	var ToSFloat = 60;
	var ToUFloat = 61;
	var ToInt = 62;
	var SafeCast = 63;
	var UnsafeCast = 64;
	var Ref = 87;
	var Unref = 88;
	var Setref = 89;
	var RefOffset = 97;
	var NullCheck = 71;
	var Throw = 68;
	var Rethrow = 69;
	var Trap = 72;
	var EndTrap = 73;
	var CleanupTrap = 102;
	var EndCleanupTrap = 103;
	/** An area of a constant number of bytes in the function's own frame (results come back through one). */
	var StackArea = 104;
	/** A field of a structure value, in place on its shape's record, else through a reader or writer (the fork's own). */
	var StructGet = 105;
	var StructSet = 106;
	/** Unchecked array element read/write: same layout as GetArray/SetArray, skipping bounds check. */
	var GetArrayUnchecked = 107;
	var SetArrayUnchecked = 108;
	/** Conditional value select: p1 = p2 ? p3 : p4. */
	var Select = 109;
	/** Unary float op: p1 = op(p2), p3 = 0 Sqrt, 1 Abs, 2 Floor, 3 Ceil, 4 Trunc, 5 Nearest. */
	var FloatUnary = 110;
	/** Checked span element load: p1 = p2[p3], extra = kind (0 elem, 1 u8, 2 i8, 3 u16, 4 i16). */
	var SpanGet = 111;

	// Opcodes Haxeon does not emit; HlModuleReader decodes them in modules other compilers wrote.
	var Bytes = 4;
	var VirtualClosure = 35;
	var DynGet = 42;
	var DynSet = 43;
	var ToVirtual = 65;
	var EnumAlloc = 91;
	var SetEnumField = 94;
	var Assert = 95;
	var Nop = 98;
	var Prefetch = 99;
	var Asm = 100;
	var Catch = 101;
}
