// A sized scalar field read or written through reflection or Dynamic holds its value: a UInt32 past 2^31 reads as the
// Int64 that holds it, and an Int8 or Int16 keeps its sign, though HashLink stores them as 32-bit and unsigned fields
// (ADR 0024, decision 5).
import runtime.DynamicAccess;

class Holder {
	public var big:UInt32 = 4000000000;
	public var small:Int8 = -5;
	public var short:Int16 = -300;
	public var byte:UInt8 = 250;
	public var word:UInt16 = 65000;

	public function new() {}
}

function main():Int {
	var holder = new Holder();
	if ('${[DynamicAccess.field(holder, "big"), DynamicAccess.field(holder, "small"), DynamicAccess.field(holder, "short")]}'
		!= "[4000000000,-5,-300]")
		return 1;
	if ('${[DynamicAccess.field(holder, "byte"), DynamicAccess.field(holder, "word")]}' != "[250,65000]")
		return 2;
	var dynamic:Dynamic = holder;
	var small:Int = dynamic.small, big:Float = dynamic.big;
	if (small != -5 || big != 4000000000.0)
		return 3;
	DynamicAccess.setField(holder, "small", -7);
	dynamic.big = 4000000001;
	if (holder.small != -7 || holder.big != 4000000001)
		return 4;
	var copy = DynamicAccess.copy(holder);
	if (copy == null || copy.big != 4000000001 || DynamicAccess.field(copy, "short") != -300)
		return 5;
	return 42;
}
