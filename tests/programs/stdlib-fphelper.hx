// FPHelper converts floats and doubles to and from their IEEE 754 bits as Haxe does, on every target.
function main():Int {
	if (runtime.FloatBits.toInt32(1.0) != 0x3F800000 || runtime.FloatBits.toInt32(-2.5) != 0xC0200000
		|| runtime.FloatBits.fromInt32(0x40000000) != 2.0)
		return 1;
	// A double is rounded to the nearest 32-bit float.
	if (runtime.FloatBits.fromInt32(runtime.FloatBits.toInt32(0.1)) == 0.1
		|| Math.abs(runtime.FloatBits.fromInt32(runtime.FloatBits.toInt32(0.1)) - 0.1) > 1e-8)
		return 2;
	if (std.Int64.toStr(runtime.FloatBits.toInt64(1.0)) != "4607182418800017408"
		|| runtime.FloatBits.fromInt64(std.Int64.make(0x3FF00000, 0)) != 1.0)
		return 3;
	return 42;
}
