// A nullable scalar field of a class is a flag and a payload (ADR 0023): reads, writes, inheritance, captures, Dynamic
// access and reflection see the field as one nullable value, and storing into it allocates nothing (counted here on
// HashLink, by Wasm parity's census on Wasm).
import runtime.DynamicAccess;
#if hl
import std.memory.Collector;
#end

class Grouped {
	public var a:Null<Int>;
	public var b:Null<Int>;
	public var c:Null<Int>;
	public var d:Null<Int>;
	public var e:Null<Int>;
	public var link:Null<Grouped> = null;
	public var start:Null<Float>;
	public var end:Null<Float>;

	public function new() {}
}

class Separated {
	public var a:Null<Int>;
	public var x:Float = 0.0;
	public var b:Null<Float>;
	public var y:Int = 0;
	public var c:Null<Int>;
	public var link:Null<Separated> = null;

	public function new() {}
}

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

class Sized {
	public var small:Null<Int8> = null;
	public var byte:Null<UInt8> = null;
	public var short:Null<Int16> = null;
	public var word:Null<UInt16> = null;
	public var big:Null<UInt32> = null;
	public var single:Null<Float32> = null;

	public function new() {}
}

/** Sized scalars split as the scalars they are computed in: storing them allocates nothing either. */
function sized():Bool {
	var target = new Sized();
	var small:Int8 = 0, byte:UInt8 = 0, short:Int16 = 0, word:UInt16 = 0, big:UInt32 = 0, single:Float32 = 0;
	#if hl
	var before = Collector.allocations();
	#end
	for (_ in 0...1000) {
		small += 1;
		byte += 1;
		short += 1;
		word += 1;
		big += 1;
		single += 1;
		target.small = small;
		target.byte = byte;
		target.short = short;
		target.word = word;
		target.big = big;
		target.single = single;
	}
	#if hl
	if (Collector.allocations() != before)
		return false;
	#end
	return target.small == -24 && target.byte == 232 && target.short == 1000 && target.word == 1000
		&& target.big == 1000 && target.single == 1000;
}

function fieldNames(object:Dynamic):String {
	var names = DynamicAccess.fields(object);
	std.Comparison.sort(names);
	return names.join(",");
}

function main():Int {
	var sample = new Separated();
	sample.a = -2147483647 - 1;
	sample.x = 2.5;
	sample.y = 42;
	var linkedSample = new Separated();
	linkedSample.c = 2147483647;
	sample.link = linkedSample;
	var values:Dynamic = sample;
	values.b = 0.0;
	DynamicAccess.setField(sample, "c", 0);
	if (DynamicAccess.fields(sample).join(",") != "a,x,b,y,c,link")
		return 17;
	var copy = DynamicAccess.copy(sample);
	DynamicAccess.setField(sample, "b", null);
	sample.a = null;
	sample.link = null;
	#if hl
	Collector.collectFully();
	#end
	if (copy == null || copy.a != -2147483647 - 1 || copy.b != 0.0 || copy.c != 0 || copy.x != 2.5 || copy.y != 42
		|| copy.link?.c != 2147483647 || sample.a != null || sample.b != null || sample.c != 0)
		return 18;

	var group = new Grouped();
	group.a = -2147483647 - 1;
	group.c = 2147483647;
	group.d = 0;
	group.e = -1;
	var linkedGroup = new Grouped();
	linkedGroup.b = 42;
	group.link = linkedGroup;
	group.start = -1.5;
	group.end = 0.0;
	if (DynamicAccess.fields(group).join(",") != "a,b,c,d,e,link,start,end")
		return 14;
	var access:Dynamic = group;
	access.b = 0;
	DynamicAccess.setField(group, "d", null);
	DynamicAccess.setField(group, "start", null);
	var saved = DynamicAccess.copy(group);
	group.b = null;
	#if hl
	Collector.collectFully();
	#end
	if (saved == null || saved.a != -2147483647 - 1 || saved.b != 0 || saved.c != 2147483647 || saved.d != null
		|| saved.e != -1 || saved.link?.b != 42 || saved.start != null || saved.end != 0.0 || group.b != null)
		return 15;

	var reading = new Reading();
	if (DynamicAccess.fields(reading).join(",") != "time,count,ready,token,label")
		return 16;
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

	if (DynamicAccess.field(reading, "time") != 4.25 || DynamicAccess.field(reading, "count") != 8
		|| !DynamicAccess.hasField(reading, "ready") || DynamicAccess.hasField(reading, "missing"))
		return 5;
	DynamicAccess.setField(reading, "time", null);
	DynamicAccess.setField(reading, "ready", true);
	if (reading.time != null || reading.ready != true || DynamicAccess.field(reading, "time") != null)
		return 6;
	if (fieldNames(reading) != "count,label,ready,time,token")
		return 7;

	var copy = DynamicAccess.copy(reading);
	reading.count = 1;
	if (copy == null || copy.count != 8 || copy.ready != true || copy.time != null)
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
		total = (total ?? 0.0) + 1.0;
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
	if (!sized())
		return 19;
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
