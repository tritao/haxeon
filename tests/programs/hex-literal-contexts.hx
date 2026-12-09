// A literal takes the type expected of it (ADR 0024). A hexadecimal literal of 0x80000000 to 0xFFFFFFFF is an Int's bits,
// negative, where an Int takes it, as Haxe reads it, and the value its digits write where an Int64, UInt32 or UInt64 does:
// declared, passed, returned, beside such an operand, or as a Null<Int64>.
class Masks {
	public static inline final LOW:Int64 = 0xFFFFFFFF;
	public static final HIGH_BIT:Int64 = 0x80000000;
}

function identity(value:Int64):Int64
	return value;

function low():Int64
	return 0xFFFFFFFF;

function main():Int {
	var color:Int = 0xFF000000, plain = 0xFFFFFFFF, small = 5;
	if (color != -16777216 || plain != -1 || (small & 0xFFFFFFFF) != 5)
		return 1;
	var declared:Int64 = 0xFFFFFFFF, wide:Int64 = 0x123456789A;
	if ('$declared' != "4294967295" || identity(0xFFFFFFFF) != declared || low() != declared)
		return 2;
	if (Masks.LOW != declared || '${Masks.HIGH_BIT}' != "2147483648")
		return 3;
	if ('${wide & 0xFFFFFFFF}' != "878082202" || (0xFFFFFFFF & wide) != (wide & 0xFFFFFFFF))
		return 4;
	if ('${(wide << 32) | 0x80000000}' != "3771334342937149440" || (declared - 1) + 0x80000000 <= declared)
		return 5;
	if (!(declared <= 0xFFFFFFFF) || declared == -1)
		return 6;
	var nullable:Null<Int64> = 0xFFFFFFFF, list:Array<Int64> = [0x80000000];
	if (nullable != declared || '${list[0]}' != "2147483648")
		return 7;
	var unsigned:UInt32 = 7;
	if ((unsigned & 0xFFFFFFFF) != 7 || !(unsigned < 0xFFFFFFFF))
		return 8;
	if (!(0xFFFFFFFF >= declared) || 0x80000000 > declared)
		return 10;
	var compound:Int64 = wide;
	compound &= 0xFFFFFFFF;
	if (compound != (wide & 0xFFFFFFFF))
		return 11;
	var colors = [0xFF000000, 0x80000000];
	if (colors[0] != color || colors[1] >= 0)
		return 12;
	// A decimal literal is what it writes everywhere; one beyond Int's range is an Int64.
	if (4294967295 != declared)
		return 9;
	return 42;
}
