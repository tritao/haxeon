// A map's keys and values may be sized scalars: each is stored, hashed and compared at its own width, and reads back
// with its sign and width (ADR 0024, decision 3).

function main():Int {
	var counts:Map<Int, UInt8> = [];
	counts.set(1, 250);
	var count:UInt8 = counts.get(1);
	count += 10;
	if (count != 4 || counts.get(1) != 250)
		return 1;
	var big:UInt32 = cast 4000000000.0;
	var weights:Map<UInt32, Float32> = [];
	weights.set(big, 0.1);
	weights.set(7, 2.5);
	var weight:Float = weights.get(big);
	if (!weights.exists(big) || weights.exists(8) || weight == 0.1 || weight != (0.1:Float32))
		return 2;
	var signed:Map<Int8, Int16> = [];
	var low:Int8 = -128;
	signed.set(low, -32768);
	signed.set(127, 32767);
	// Int8 + Int16 is an Int16 and wraps at 16 bits; widened first, the sum is exact.
	var wrapped:Int16 = 0, total = 0;
	for (key => value in signed) {
		wrapped += key + value;
		total += (key:Int) + (value:Int);
	}
	if (wrapped != -2 || total != -2 || signed.get(low) != -32768)
		return 3;
	if (!signed.remove(low) || signed.exists(low) || [for (key in signed.keys()) key].length != 1)
		return 4;
	var huge:UInt64 = cast 1;
	huge <<= 63;
	var flags:Map<UInt64, Bool> = [huge => true];
	var other:UInt64 = cast 1;
	other <<= 62;
	if (!flags.exists(huge) || flags.exists(other) || '${[for (key in flags.keys()) key][0]}' != "9223372036854775808")
		return 5;
	// A key past the Int64 range prints unsigned in the map's own text too, which reads its keys through Dynamic.
	if ('$flags' != "[9223372036854775808 => true]")
		return 7;
	var named:Map<String, UInt16> = ["max" => 65535];
	var max:UInt16 = named["max"] ?? 0;
	max++;
	if (max != 0 || '$named' != "[max => 65535]")
		return 6;
	return 42;
}
