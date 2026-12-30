import std.process.Environment;

/**
 * 64-bit integer conversions the x86-64 JIT once got wrong: a 64-bit integer converts to Float from all 64 bits (the
 * conversion read only the low 32), and to Int as its low 32 bits. Values pass through functions so the conversions are
 * not folded.
 */
class JitInt64ConversionsMain {
	@:noInline static function toFloat(v:Int64):Float
		return v.toFloat();

	@:noInline static function toInt(v:Int64):Int
		return v.toInt();

	static function check(ok:Bool, message:String):Void {
		if (!ok) {
			println("FAIL: " + message);
			Environment.exit(1);
		}
	}

	static function main():Void {
		var negative:Int64 = -5, wide:Int64 = -3000000000, high:Int64 = 4294967296;
		check(toFloat(negative) == -5, "-5 converts to " + toFloat(negative));
		check(toFloat(wide) == -3000000000.0, "-3000000000 converts to " + toFloat(wide));
		check(toFloat(high) == 4294967296.0, "2^32 converts to " + toFloat(high));
		check(toInt(negative) == -5 && toInt(high) == 0 && toInt(wide) == 1294967296,
			'Int conversions gave ${toInt(negative)}, ${toInt(high)} and ${toInt(wide)}');
		println("PASS: 64-bit integers convert to Float and Int from all their bits");
	}
}
