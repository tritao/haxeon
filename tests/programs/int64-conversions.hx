// An Int64 converts to Float from all 64 bits, exact below 2^53, and to Int as its low 32 bits, as Int arithmetic wraps.
@:noInline function float(value:Int64):Float return value.toFloat();
@:noInline function int(value:Int64):Int return value.toInt();
function main():Int {
	var negative:Int64 = -5, wide:Int64 = -3000000000, high:Int64 = 4294967296, top:Int64 = 9007199254740993;
	if (float(negative) != -5 || float(wide) != -3000000000.0 || float(high) != 4294967296.0)
		return 1;
	if (float(top) != 9007199254740992.0)
		return 2;
	if (int(negative) != -5 || int(high) != 0 || int(wide) != 1294967296 || int(top) != 1)
		return 3;
	return haxe.Int64.toInt(wide) == 1294967296 && haxe.Int64.toFloat(high) == 4294967296.0 ? 42 : 4;
}
