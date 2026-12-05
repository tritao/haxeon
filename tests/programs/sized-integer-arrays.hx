// An array of a sized integer keeps each element at its width and reads it back with its sign: Int8 and Int16 signed,
// the unsigned types as their unsigned value (ADR 0024).

class Pixels {
	public final bytes:Array<UInt8> = [];

	public function new() {}

	public function add(red:UInt8, green:UInt8, blue:UInt8):Int {
		bytes.push(red);
		bytes.push(green);
		return bytes.push(blue);
	}
}

function sum(values:Array<Int16>):Int {
	var total = 0;
	for (value in values)
		total += value;
	return total;
}

function main():Int {
	// Each element reads back as the value stored, at either end of its range.
	var signed:Array<Int8> = [-128, 127, -1];
	var bytes:Array<UInt8> = [255, 0, 128];
	var shorts:Array<Int16> = [-32768, 32767];
	var words:Array<UInt16> = [65535, 1];
	var large:Array<UInt32> = [0xFFFFFFFF, 0x80000000];
	var huge:Array<UInt64> = [0xFFFFFFFFFFFFFFFF, 2];
	if (signed[0] != -128 || signed[1] != 127 || signed[2] != -1 || bytes[0] != 255 || bytes[2] != 128)
		return 1;
	if (shorts[0] != -32768 || sum(shorts) != -1 || words[0] != 65535 || words[0] + words[1] != 0)
		return 2;
	if (large[0] != 0xFFFFFFFF || !(large[0] > large[1]) || huge[0] / huge[1] != 0x7FFFFFFFFFFFFFFF)
		return 3;
	// A write wraps to the element's width as any assignment to the type does.
	var next:UInt8 = bytes[0];
	next++;
	bytes[1] = next;
	signed[2] = signed[0] - 1;
	if (bytes[1] != 0 || signed[2] != 127)
		return 4;
	// Every array operation keeps the width and the sign.
	signed.unshift(-5);
	signed.insert(1, -6);
	if (signed.length != 5 || signed.indexOf(-6) != 1 || signed.pop() != 127 || signed.shift() != -5)
		return 5;
	if (!signed.remove(-6) || signed.remove(-6) || signed.length != 2)
		return 6;
	var joined = signed.concat([-1, -2]);
	joined.reverse();
	if (joined[0] != -2 || joined.slice(1, 2)[0] != -1 || joined.splice(0, 2)[1] != -1 || joined.length != 2)
		return 7;
	var copy = large.copy();
	copy.resize(3);
	if (copy[2] != 0 || copy[0] != 0xFFFFFFFF || copy.indexOf(0x80000000) != 1)
		return 8;
	var pixels = new Pixels();
	pixels.add(200, 100, 50);
	if (pixels.add(255, 254, 253) != 6 || pixels.bytes[3] != 255)
		return 9;
	// Text, Dynamic and Array<Dynamic> see each element's value, signed or unsigned.
	var any:Dynamic = large;
	var view:Array<Dynamic> = cast signed;
	if ('$signed $large $huge' != "[-128,127] [4294967295,2147483648] [18446744073709551615,2]" || any[0] != 4294967295
		|| view[0] != -128)
		return 10;
	view[1] = -3;
	// A push through the view stores at the element's width too: -260 wraps to the Int8 -4.
	if (view.push(-260) != 3 || signed[2] != -4 || view.pop() != -4)
		return 12;
	// Int16 - Int16 is an Int16 and would wrap: the comparator compares.
	shorts.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
	if (signed[1] != -3 || shorts[0] != -32768 || words.map(word -> word * 2)[0] != 65534
		|| bytes.filter(byte -> byte > 127).length != 2 || !words.contains(65535))
		return 11;
	return 42;
}
