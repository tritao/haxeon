// UInt32 and UInt64 go where any number goes: arguments, results, fields, statics, captured variables, interface methods
// and Null<T> (ADR 0024).
import runtime.DynamicAccess;

interface Counter {
	function advance(by:UInt64):UInt64;
}

class Ticks implements Counter {
	public static var created:UInt32 = 0;

	public var total:UInt64 = 0;
	public var last:Null<UInt32> = null;
	public var limit:Null<UInt64> = null;

	public function new() {
		created++;
	}

	public function advance(by:UInt64):UInt64 {
		total += by;
		return total;
	}
}

function halve(value:Null<UInt32>):Null<UInt32>
	return value == null ? null : value / 2 > 1 ? value >> 1 : value;

function largest(a:UInt64, b:UInt64):UInt64
	return a > b ? a : b;

function main():Int {
	var ticks = new Ticks();
	var counter:Counter = ticks;
	var top:UInt64 = 0xFFFFFFFFFFFFFFFF;
	// A UInt64 crosses an interface call and comes back unsigned.
	if (counter.advance(0x8000000000000000) != 0x8000000000000000 || largest(top, 1) != top)
		return 1;
	if (Ticks.created != 1 || ticks.total <= 1)
		return 2;
	// Null<UInt32> and Null<UInt64> hold every value and null apart.
	if (ticks.last != null || ticks.limit != null)
		return 3;
	ticks.last = 0xFFFFFFFF;
	ticks.limit = top;
	var last = ticks.last, limit = ticks.limit;
	if (last == null || last != 0xFFFFFFFF || limit == null || limit != top)
		return 4;
	if (halve(0xFFFFFFFE) != 0x7FFFFFFF || halve(null) != null)
		return 5;
	// A captured UInt64 and a function value that takes one.
	var step:UInt64 = 0x100000000;
	var add = (value:UInt64) -> value + step;
	var apply:(UInt64) -> UInt64 = add;
	if (apply(top) != 0xFFFFFFFF)
		return 6;
	// Text and Dynamic keep a field's unsigned value.
	var boxed:Dynamic = ticks;
	if ('${ticks.total} ${ticks.last} ${ticks.limit}' != "9223372036854775808 4294967295 18446744073709551615"
		|| DynamicAccess.field(boxed, "total") == null)
		return 7;
	ticks.last = null;
	ticks.limit = null;
	if ('${ticks.last} ${ticks.limit}' != "null null")
		return 8;
	return 42;
}
