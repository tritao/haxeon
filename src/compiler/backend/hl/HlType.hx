package compiler.backend.hl;

/** HashLink type tags as serialized in an HLB file. */
enum abstract HlType(Int) from Int to Int {
	var Void = 0;
	var Ui8 = 1;
	var Ui16 = 2;
	var I32 = 3;
	var I64 = 4;
	var F32 = 5;
	var F64 = 6;
	var Bool = 7;
	var Bytes = 8;
	var Dyn = 9;
	var Fun = 10;
	var Obj = 11;
	var Array = 12;
	var Type = 13;
	var Ref = 14;
	var Virtual = 15;
	var DynObj = 16;
	var Abstract = 17;
	var Enum = 18;
	var Null = 19;
	var Method = 20;
	var Struct = 21;
	var Packed = 22;
	var Guid = 23;
	var EnumTag = 24;
}

/**
 * How a flavored scalar's bits hold its value: an 8- or 16-bit storage type read signed, a 32-bit one read unsigned. HashLink
 * has no such kinds; a field declared with one boxes, converts and prints as the value it holds (`hl.h`'s `HL_VALUE_*`).
 */
enum abstract HlValueKind(Int) from Int to Int {
	var Signed = 1;
	var Unsigned = 2;

	/** The byte the bytecode writes before a flavored scalar's storage kind and value kind (`hl.h`'s `HFLAVORED`). */
	public static inline final MARKER = 0x7F;
}
