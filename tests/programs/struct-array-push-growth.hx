// An `Array` of structs grows as elements are pushed: it doubles its lanes, writes the element straight into them and, on
// HashLink, frees the lanes it outgrew. The elements keep their values through every growth, pushed values are copies, and a
// push allocates no more than the growth needs (`allocations`).
struct Vec3 {
	public var x:Float;
	public var y:Float;
	public var z:Float;
}

struct Quat {
	public var x:Float;
	public var y:Float;
	public var z:Float;
	public var w:Float;
}

struct Frame {
	public var origin:Vec3;
	public var rotation:Quat;
	public var scale:Float;
}

struct Packed {
	public var flag:Bool;
	public var byte:UInt8;
	public var small:Int16;
	public var word:Int;
	public var single:Float32;
	public var wide:Int64;
	public var negative:Int8;
	public function new(n:Int) {
		flag = n % 2 == 0;
		byte = cast(n & 255);
		small = cast((n & 0x7fff) - 100);
		word = n * 65537;
		single = cast(n * 0.5);
		wide = wideOf(n);
		negative = cast(-(n & 127));
	}
}

class Owner {
	public var id:Int;
	public function new(id:Int) this.id = id;
}

struct Entry {
	public var owner:Owner;
	public var label:String;
	public var packed:Packed;
	public var maybe:Null<Vec3>;
	public function new(n:Int, owner:Owner) {
		this.owner = owner;
		label = "e" + n;
		packed = new Packed(n);
		maybe = n % 3 == 0 ? null : new Vec3(n, 0.0, 1.0);
	}
}

final COUNTS = [0, 1, 3, 4, 5, 6, 7, 8, 9, 31, 32, 33, 1000];

function frame(n:Int):Frame
	return new Frame(new Vec3(n, n + 0.5, -n), new Quat(n * 2.0, 0.25, 1e300, 1.0), n * 0.125);

function isFrame(value:Frame, n:Int):Bool
	return value.origin.x == n && value.origin.y == n + 0.5 && value.origin.z == -n && value.rotation.x == n * 2.0
		&& value.rotation.y == 0.25 && value.rotation.z == 1e300 && value.rotation.w == 1.0 && value.scale == n * 0.125;

function wideOf(n:Int):Int64
	return Int64.fromHalves(n * 3, n * 65537);

function isPacked(value:Packed, n:Int):Bool
	return value.flag == (n % 2 == 0) && (value.byte:Int) == (n & 255) && (value.small:Int) == (n & 0x7fff) - 100
		&& value.word == n * 65537 && value.single == n * 0.5
		&& value.wide == wideOf(n) && (value.negative:Int) == -(n & 127);

function isEntry(value:Entry, n:Int, owner:Owner):Bool {
	var maybe = value.maybe;
	return value.owner == owner && value.label == "e" + n && isPacked(value.packed, n)
		&& (n % 3 == 0 ? maybe == null : maybe != null && maybe.x == n && maybe.z == 1.0);
}

/** Every element of every length, one lane capacity after another, and what each push returns. */
function grows():Int {
	var owner = new Owner(7);
	for (count in COUNTS) {
		var frames:Array<Frame> = [],
			values:Array<Packed> = [],
			entries:Array<Entry> = [],
			nullable:Array<Null<Packed>> = [];
		for (index in 0...count) {
			if (frames.push(frame(index)) != index + 1) return 1;
			if (values.push(new Packed(index)) != index + 1
				|| entries.push(new Entry(index, owner)) != index + 1) return 2;
			if (nullable.push(index % 5 == 0 ? null : new Packed(index)) != index + 1) return 3;
		}
		if (frames.length != count || values.length != count || entries.length != count) return 4;
		for (index in 0...count) {
			if (!isFrame(frames[index], index) || !isPacked(values[index], index)) return 5;
			if (!isEntry(entries[index], index, owner)) return 6;
			var value = nullable[index];
			if (index % 5 == 0 ? value != null : value == null || !isPacked(value, index)) return 7;
		}
	}
	return 0;
}

/** An element pushed into its own array while it grows, and values changed after they are pushed. */
function copies():Int {
	var frames = [frame(3)];
	for (_ in 0...200) frames.push(frames[0]);
	for (value in frames) if (!isFrame(value, 3)) return 1;
	var value = frame(1), out:Array<Frame> = [];
	out.push(value);
	value.origin.x = 99.0;
	if (!isFrame(out[0], 1)) return 2;
	var read = out[0];
	read.scale = 99.0;
	out[0].origin.y = 7.5;
	if (out[0].scale != 0.125 || out[0].origin.y != 7.5 || read.origin.y != 1.5) return 3;
	// Two names of one array see each growth; a copy sees none.
	var alias = out, copy = out.copy();
	for (index in 1...100) alias.push(frame(index));
	if (out.length != 100 || copy.length != 1 || !isFrame(out[99], 99) || copy[0].origin.y != 7.5) return 4;
	copy.push(frame(5));
	return isFrame(copy[1], 5) && isFrame(out[1], 1) ? 0 : 5;
}

/** A slot a shorter array leaves holds nothing of the element it had, and an insertion moves the elements after it. */
function reusedSlots():Int {
	var owner = new Owner(1), other = new Owner(2), entries:Array<Entry> = [];
	for (index in 0...20) entries.push(new Entry(index, owner));
	entries.truncate(6);
	for (index in 6...40) entries.push(new Entry(index * 3, other));
	for (index in 0...6) if (!isEntry(entries[index], index, owner)) return 1;
	for (index in 6...40) if (!isEntry(entries[index], index * 3, other)) return 2;
	entries.insert(3, new Entry(77, other));
	entries.insert(entries.length, new Entry(78, owner));
	if (entries.length != 42 || !isEntry(entries[3], 77, other) || !isEntry(entries[4], 3, owner)
		|| !isEntry(entries[41], 78, owner)) return 3;
	while (entries.length > 0) entries.pop();
	for (index in 0...10) entries.push(new Entry(index, owner));
	for (index in 0...10) if (!isEntry(entries[index], index, owner)) return 4;
	var refused = false;
	try {
		entries[entries.length + 1] = new Entry(1, owner);
	} catch (_:Exception) {
		refused = true;
	}
	return refused && entries.length == 10 ? 0 : 5;
}

/** Iterating an array that a push grows, and pushing through a view of it as an `Array<Dynamic>`. */
function views():Int {
	var frames = [frame(0), frame(1)], seen = 0;
	for (index in 0...50) {
		seen += Math.trunc(frames[index].origin.x);
		frames.push(frame(index + 2));
	}
	if (seen != 1225 || frames.length != 52) return 1;
	var d:Dynamic = {frames: frames}, dynamics:Array<Dynamic> = cast d.frames;
	for (index in 52...80) dynamics.push(frame(index));
	for (index in 0...dynamics.length) if (dynamics[index].origin.x != index) return 2;
	var reserved:Array<Frame> = [];
	reserved.reserve(100);
	for (index in 0...150) reserved.push(frame(index));
	for (index in 0...150) if (!isFrame(reserved[index], index)) return 3;
	return 0;
}

/** The bytes a push may allocate on HashLink: a growing array's lanes double, a reserved array's are exactly its size. */
function allocations():Int {
	#if !wasm
	final count = 100000, size = 64.0, value = frame(1);
	final before = std.memory.Collector.allocatedBytes();
	final grown:Array<Frame> = [];
	for (_ in 0...count) grown.push(value);
	final after = std.memory.Collector.allocatedBytes();
	final reserved:Array<Frame> = [];
	reserved.reserve(count);
	for (_ in 0...count) reserved.push(value);
	final last = std.memory.Collector.allocatedBytes();
	if (!isFrame(grown[count - 1], 1) || !isFrame(reserved[count - 1], 1)) return 1;
	// 4 + 8 + ... + 131072 slots, 2.62 for each element.
	if ((after - before).toFloat() / count > size * 2.7) return 2;
	if ((last - after).toFloat() / count > size * 1.05) return 3;
	#end
	return 0;
}

function main():Int {
	var groups = [grows, copies, reusedSlots, views, allocations];
	for (index in 0...groups.length) {
		var failed = groups[index]();
		if (failed != 0) return 100 + index * 10 + failed;
	}
	return 42;
}
