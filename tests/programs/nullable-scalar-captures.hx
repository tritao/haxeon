// A captured nullable scalar is a flag and a payload in its cell or closure environment, and a nullable scalar passed to a
// direct call is one as its argument (ADR 0023): neither allocates (counted here on HashLink, by Wasm parity's census on
// Wasm), and values that reach a box, a virtual call, a closure, a container or reflection keep their values.
import runtime.DynamicAccess;
#if hl
import std.memory.Collector;
#end

function number(value:Null<Int>):Int
	return value == null ? -1 : value;

function real(value:Null<Float>):Float
	return value == null ? -1.0 : value;

function truth(value:Null<Bool>):Int
	return value == null ? -1 : value ? 1 : 0;

function wide(value:Null<Int64>):Int64
	return value == null ? (-1:Int64) : value;

function forward(value:Null<Int>):Int
	return number(value);

function identity(value:Null<Int>):Null<Int>
	return value;

class Base {
	public function new() {}

	public function read(value:Null<Int>):Int
		return number(value);
}

class Doubling extends Base {
	override public function read(value:Null<Int>):Int
		return value == null ? -2 : value * 2;
}

class Held {
	public var count:Null<Int> = null;

	public function new() {}
}

/** Direct calls with null and non-null arguments and results, whose allocations do not depend on `n`. */
function passing(n:Int):Int {
	var total = 0, wides:Int64 = 0;
	for (index in 0...n) {
		var some = index % 3 == 0 ? null : index + 1000;
		total += number(some) + number(null) + forward(some) + number(identity(some));
		total += real(index % 3 == 0 ? null : index * 0.5) > 0.0 ? 1 : 0;
		total += truth(index % 3 == 0 ? null : index % 2 == 0) + truth(null);
		wides = wides + wide(index % 3 == 0 ? null : (index:Int64)) + wide(null);
	}
	return total + (wides == (0:Int64) ? 0 : 1);
}

/** Captured variables written and read on both sides of the closures; the closures are made once for any `n`. */
function capturing(n:Int):Int {
	var last:Null<Int> = null;
	var time:Null<Float> = null;
	var flag:Null<Bool> = null;
	var token:Null<Int64> = null;
	final read = () -> number(last) + (real(time) > 0.0 ? 1 : 0) + truth(flag) + (wide(token) > (0:Int64) ? 1 : 0);
	final write = function(index:Int):Void {
		time = index % 3 == 0 ? null : index * 0.5;
		token = index % 3 == 0 ? null : (index + 1000:Int64);
	};
	var total = 0;
	for (index in 0...n) {
		last = index % 3 == 0 ? null : index + 1000;
		flag = index % 3 == 0 ? null : index % 2 == 0;
		write(index);
		total += read();
		if (last != null)
			total += last;
	}
	return total;
}

/** A value captured without a write lives in the closure's environment, and a nested closure copies it on. */
function byValue():Int {
	var some:Null<Int> = identity(1000), none:Null<Int> = identity(null);
	final outer = () -> {
		final inner = () -> number(some) + number(none);
		return inner();
	};
	return outer();
}

/** A local a handler reads is kept in a cell. */
function handled():Int {
	var seen:Null<Int> = null;
	try {
		seen = 40;
		throw "stop";
	} catch (error:Dynamic) {
		return number(seen);
	}
}

/** A captured value that reaches each boundary keeps its value. */
function boundaries():Int {
	var value:Null<Int> = null;
	final read = () -> value;
	final write = (next:Null<Int>) -> {
		value = next;
	};
	if (read() != null || number(value) != -1)
		return 1;
	write(1000);
	var boxed:Dynamic = read();
	var list:Array<Null<Int>> = [value, null];
	var held = new Held();
	held.count = value;
	var shapes:Array<Base> = [new Base(), new Doubling()];
	final call:Null<Int>->Int = number;
	if (boxed != 1000 || list[0] != 1000 || list[1] != null || held.count != 1000)
		return 2;
	if (shapes[0].read(value) != 1000 || shapes[1].read(value) != 2000 || call(value) != 1000)
		return 3;
	if (DynamicAccess.field(held, "count") != 1000)
		return 4;
	write(null);
	boxed = read();
	if (boxed != null || shapes[1].read(value) != -2 || call(value) != -1)
		return 5;
	return 0;
}

function main():Int {
	if (byValue() != 999 || handled() != 40 || boundaries() != 0)
		return 1;
	#if hl
	var before = Collector.allocations();
	#end
	final passed = passing(1000);
	#if hl
	if (Collector.allocations() != before)
		return 2;
	// The closures, their environments and the cells, made once whatever the loop's length.
	before = Collector.allocations();
	capturing(0);
	final setup = Collector.allocations() - before;
	before = Collector.allocations();
	#end
	final captured = capturing(1000);
	#if hl
	if (Collector.allocations() - before != setup)
		return 3;
	#end
	if (passed != 2993665 || captured != 1998331)
		return 4;
	return 42;
}

/** The loops of `main`, which Wasm parity runs and counts the allocations of. */
class NullableArgumentCensus {
	public static function perform(n:Int):Int
		return passing(n);

	public static function capture(n:Int):Int
		return capturing(n);
}
