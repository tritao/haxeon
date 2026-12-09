// Flags kept in an Int64: the synthesized members work on all 64 bits, the top one included.
enum abstract Wide(Int64) implements Flags {
	var None = 0;
	var Low = 1;
	var Bit31 = 0x80000000;
	var Bit32 = 0x100000000;
	var Top = 0x8000000000000000;
	var Edges = Low | Top;
}

function raw<T:Flags>(value:T):Int64
	return value.rawValue;

function main():Int {
	var value = Wide.Low.insert(Wide.Top);
	if (value != Wide.Edges || !value.contains(Wide.Top) || value.contains(Wide.Bit32))
		return 1;
	if (value.remove(Wide.Low) != Wide.Top || !Wide.Top.isSingle() || value.isSingle() || !Wide.empty().isEmpty())
		return 2;
	if (Wide.Bit31.rawValue != 2147483648 || Wide.Top.rawValue != Int64.MIN || raw(Wide.Bit32) != 4294967296)
		return 3;
	if ((Wide.Bit31 | Wide.Bit32) & Wide.Bit32 != Wide.Bit32)
		return 4;
	if (Wide.fromRaw(0x180000000) != (Wide.Bit31 | Wide.Bit32))
		return 5;
	var caught = false;
	try {
		Wide.fromRaw(2);
	} catch (_:Dynamic) {
		caught = true;
	}
	if (!caught)
		return 6;
	if (Wide.Edges.toString() != "Wide.Edges" || (Wide.Bit31 | Wide.Bit32).toString() != "Wide[Bit31 | Bit32]")
		return 7;
	return 42;
}
