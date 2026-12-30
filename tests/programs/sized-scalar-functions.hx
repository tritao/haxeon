// Sized scalars as arguments, results, class fields, static constants, captured variables, function values, interface
// methods and Null<T> (ADR 0024 step 4).
import runtime.DynamicAccess;

interface Scaler {
	function scale(value:Float32):Float32;
}

class Doubler implements Scaler {
	public var factor:Float32 = 2;
	public var level:UInt8 = 250;
	public var limit:Null<Int16> = null;
	public var ratio:Null<Float32> = null;

	public static inline final STEP:Float32 = 0.5;
	public static var count:Int8 = 0;

	public function new() {}

	public function scale(value:Float32):Float32
		return value * factor;

	public function raise(by:UInt8):UInt8 {
		level += by;
		return level;
	}
}

function damage(amount:Float32, armor:UInt8):Float32
	return amount - armor * Doubler.STEP;

function halve(value:Null<Float32>):Null<Float32>
	return value == null ? null : value / 2;

function main():Int {
	if (damage(10, 4) != 8)
		return 1;
	var doubler = new Doubler();
	var scaler:Scaler = doubler;
	if (scaler.scale(1.25) != 2.5)
		return 2;
	if (doubler.raise(10) != 4 || doubler.level != 4)
		return 3;
	Doubler.count--;
	if (Doubler.count != -1)
		return 4;
	if (halve(null) != null || halve(3) != 1.5)
		return 5;
	doubler.limit = 300;
	doubler.ratio = 0.25;
	if (doubler.limit != 300 || doubler.ratio != 0.25)
		return 6;
	var offset:Float32 = 0.5;
	var shift = (value:Float32) -> value + offset;
	var apply:(Float32) -> Float32 = shift;
	if (apply(1) != 1.5)
		return 7;
	// 2^24 + 0.5 rounds back to 2^24 in the Float32 closure; computed in a Float it would reach 2^24 + 1 here.
	var big:Float32 = 16777216;
	var result:Float = apply(big);
	if (result + 0.5 != 16777216.5)
		return 8;
	var boxed:Dynamic = doubler;
	DynamicAccess.setField(boxed, "level", 300);
	// A reflected Float32 or UInt8 field is a number Dynamic compares by value with an Int.
	if (doubler.level != 44 || DynamicAccess.field(boxed, "level") != 44 || DynamicAccess.field(boxed, "factor") != 2)
		return 9;
	return 42;
}
