// A nullable scalar field of a class is a flag and a payload (ADR 0023): reads, writes, inheritance, captures, Dynamic
// access and reflection see the field as one nullable value, and storing into it allocates nothing (counted here on
// HashLink, by Wasm parity's census on Wasm).
#if hl
import std.memory.Collector;
#end

class Reading {
	public var time:Null<Float> = null;
	public var count:Null<Int> = 3;
	public var ready:Null<Bool> = null;
	public var token:Null<Int64> = null;
	public var label:String = "reading";

	public function new() {}
}

class Sample extends Reading {
	public var extra:Null<Int> = null;

	public function new() {
		super();
	}
}

function fieldNames(object:Dynamic):String {
	var names = Reflect.fields(object);
	names.sort(Reflect.compare);
	return names.join(",");
}

function main():Int {
	var reading = new Reading();
	if (reading.time != null || reading.count != 3 || reading.ready != null || reading.token != null)
		return 1;
	reading.time = 1.5;
	reading.count = null;
	reading.ready = false;
	reading.token = (5:Int64);
	if (reading.time != 1.5 || reading.count != null || reading.ready != false || reading.token != (5:Int64))
		return 2;

	var dynamic:Dynamic = reading;
	if (dynamic.time != 1.5 || dynamic.count != null || dynamic.ready != false)
		return 3;
	dynamic.time = 4.25;
	dynamic.count = 8;
	if (reading.time != 4.25 || reading.count != 8)
		return 4;

	if (Reflect.field(reading, "time") != 4.25 || Reflect.field(reading, "count") != 8
		|| !Reflect.hasField(reading, "ready") || Reflect.hasField(reading, "missing"))
		return 5;
	Reflect.setField(reading, "time", null);
	Reflect.setField(reading, "ready", true);
	if (reading.time != null || reading.ready != true || Reflect.field(reading, "time") != null)
		return 6;
	if (fieldNames(reading) != "count,label,ready,time,token")
		return 7;

	var copy:Reading = Reflect.copy(reading);
	reading.count = 1;
	if (copy.count != 8 || copy.ready != true || copy.time != null)
		return 8;

	var sample = new Sample();
	sample.time = 9.0;
	sample.extra = 2;
	var base:Reading = sample;
	if (base.time != 9.0 || sample.extra != 2 || fieldNames(sample) != "count,extra,label,ready,time,token")
		return 9;

	var other = new Reading();
	other.time = sample.time;
	other.count = other.count == null ? null : other.count + 1;
	if (other.time != 9.0 || other.count != 4)
		return 10;

	var total:Null<Float> = null;
	var add = function():Null<Float> {
		total = (total == null ? 0.0 : total) + 1.0;
		return total;
	};
	add();
	if (add() != 2.0)
		return 11;

	#if hl
	var before = Collector.allocations();
	#end
	for (index in 0...1000) {
		reading.time = index * 0.5;
		reading.count = index;
		reading.ready = index % 2 == 0;
		reading.token = (index:Int64);
	}
	#if hl
	if (Collector.allocations() != before)
		return 12;
	#end
	if (reading.time != 499.5 || reading.count != 999 || reading.ready != false || reading.token != (999:Int64))
		return 13;
	return 42;
}

/** Stores into split fields, which Wasm parity runs `n` times and counts the allocations of. */
class NullableFieldCensus {
	static var reading:Null<Reading> = null;

	public static function prepare():Void
		reading = new Reading();

	public static function perform(n:Int):Int {
		var target = reading;
		if (target == null)
			return -1;
		var total = 0;
		for (index in 0...n) {
			target.time = index * 0.5;
			target.count = index;
			target.ready = index % 2 == 0;
			target.token = (index:Int64);
			total += target.count ?? 0;
		}
		return total;
	}
}
