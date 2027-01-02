import std.bytes.Bytes;
import std.memory.Arena;
#if !wasm
import runtime.memory.NativeArena;
import runtime.memory.RawPtr;
#end

/** Whether `action` throws an `Exception`. */
function throws(action:() -> Void):Bool {
	try {
		action();
	} catch (_:Exception) {
		return true;
	}
	return false;
}

/** Two narrow fields: 4 bytes, 2-aligned. */
struct Pair16 {
	public var wide:Int16;
	public var narrow:UInt8;

	public function new(wide:Int16, narrow:UInt8) {
		this.wide = wide;
		this.narrow = narrow;
	}
}

/** A byte, then an Int padded to 4. */
struct Padded {
	public var tag:UInt8;
	public var value:Int;

	public function new(tag:UInt8, value:Int) {
		this.tag = tag;
		this.value = value;
	}
}

abstract Meters(Float) {
	public inline function new(value:Float)
		this = value;

	public inline function value():Float
		return this;
}

/** Every kind of flat field, padding between them, and a nested struct. */
struct Mixed {
	public var flag:Bool;
	public var tiny:Int8;
	public var big:Int64;
	public var single:Float32;
	public var double:Float;
	public var inner:Pair16;
	public var count:Int;
	public var word:UInt16;
	public var bits:UInt32;
	public var huge:UInt64;
	public var distance:Meters;

	public function new(flag:Bool, tiny:Int8, big:Int64, single:Float32, double:Float, inner:Pair16, count:Int,
			word:UInt16, bits:UInt32, huge:UInt64, distance:Meters) {
		this.flag = flag;
		this.tiny = tiny;
		this.big = big;
		this.single = single;
		this.double = double;
		this.inner = inner;
		this.count = count;
		this.word = word;
		this.bits = bits;
		this.huge = huge;
		this.distance = distance;
	}
}

/** No fields: its layout still takes a byte, as `sizeof` says. */
struct Empty {
	public function new() {}
}

/** A particle of a simulation, as a hot loop keeps them in an arena. */
struct Particle {
	public var x:Float32;
	public var y:Float32;
	public var alive:Bool;

	public function new(x:Float32, y:Float32, alive:Bool) {
		this.x = x;
		this.y = y;
		this.alive = alive;
	}
}

/** A struct of any two flat values, laid out for the ones it is given. */
struct Both<A, B> {
	public var a:A;
	public var b:B;

	@:noGc public function new(a:A, b:B) {
		this.a = a;
		this.b = b;
	}
}

/** A struct that holds a generic one, laid out as the others are. */
@:portable @:assertLayout(12, "both", 0, "label", 8) struct Labelled {
	public var both:Both<UInt8, Int>;
	public var label:UInt8;

	public function new(both:Both<UInt8, Int>, label:UInt8) {
		this.both = both;
		this.label = label;
	}
}

/** Portable whatever it is given, as its bound says. */
@:portable struct Tagged<T:Portable> {
	public var tag:UInt8;
	public var value:T;

	public function new(tag:UInt8, value:T) {
		this.tag = tag;
		this.value = value;
	}
}

/** A property computed on each read takes no room, generic or not. */
struct Computed {
	public var first:Int;
	public var twice(get, never):Int;
	public var last:UInt8;

	function get_twice():Int
		return first * 2;

	public function new(first:Int, last:UInt8) {
		this.first = first;
		this.last = last;
	}
}

struct ComputedOf<T> {
	public var first:T;
	public var constant(get, never):Int;
	public var last:UInt8;

	function get_constant():Int
		return 5;

	public function new(first:T, last:UInt8) {
		this.first = first;
		this.last = last;
	}
}

enum abstract Code(Int) {
	var One = 1;
	var Three = 3;
}

function sample():Mixed
	return new Mixed(true, -128, -1234567890123, 1.5, -2.25, new Pair16(-32768, 255), 0x7FFFFFFF, 65535, 0xFFFFFFFF,
		0x8000000000000001, new Meters(12.5));

function sameMixed(a:Mixed, b:Mixed):Bool
	return a.flag == b.flag && a.tiny == b.tiny && a.big == b.big && a.single == b.single && a.double == b.double
		&& a.inner.wide == b.inner.wide && a.inner.narrow == b.inner.narrow && a.count == b.count && a.word == b.word
		&& a.bits == b.bits && a.huge == b.huge && a.distance.value() == b.distance.value();

/** Sizes and alignments are the struct layout's: each field at a multiple of its size, the whole at the widest's. */
function layouts():Int {
	if (Bytes.sizeOf<Pair16>() != 4 || Bytes.alignOf<Pair16>() != 2)
		return 1;
	if (Bytes.sizeOf<Padded>() != 8 || Bytes.alignOf<Padded>() != 4)
		return 2;
	// flag 0, tiny 1, big 8, single 16, double 24, inner 32, count 36, word 40, bits 44, huge 48, distance 56.
	if (Bytes.sizeOf<Mixed>() != 64 || Bytes.alignOf<Mixed>() != 8)
		return 3;
	if (Bytes.sizeOf<Empty>() != 1 || Bytes.alignOf<Empty>() != 1)
		return 4;
	if (Bytes.sizeOf<Particle>() != 12 || Bytes.alignOf<Particle>() != 4)
		return 5;
	if (Bytes.sizeOf<Bool>() != 1 || Bytes.sizeOf<UInt16>() != 2 || Bytes.sizeOf<Int>() != 4
		|| Bytes.sizeOf<Float32>() != 4 || Bytes.sizeOf<Int64>() != 8 || Bytes.alignOf<Float>() != 8
		|| Bytes.sizeOf<Meters>() != 8)
		return 6;
	// The same layout `sizeof` and `offsetof` give.
	if (sizeof<Mixed>() != Bytes.sizeOf<Mixed>() || alignof<Mixed>() != Bytes.alignOf<Mixed>()
		|| offsetof<Mixed>("huge") != 48)
		return 7;
	return 0;
}

/** A struct written and read back at any position, little-endian at each field's offset, padding untouched. */
function roundTrips():Int {
	var bytes = Bytes.alloc(80);
	bytes.fill(0, 80, 0xEE);
	bytes.setStruct(3, sample());
	if (!sameMixed(bytes.getStruct<Mixed>(3), sample()))
		return 11;
	// Inferred from the expected type, and written with the type explicitly.
	var expected:Mixed = bytes.getStruct(3);
	bytes.setStruct<Mixed>(13, expected);
	if (!sameMixed(bytes.getStruct<Mixed>(13), sample()))
		return 12;
	var padded = Bytes.alloc(8);
	padded.fill(0, 8, 0x55);
	padded.setStruct(0, new Padded(0xAB, 0x01020304));
	if (padded.get(0) != 0xAB || padded.get(1) != 0x55 || padded.get(3) != 0x55 || padded.get(4) != 4
		|| padded.get(5) != 3 || padded.get(6) != 2 || padded.get(7) != 1)
		return 13;
	// The value read is a copy: changing it leaves the bytes as they were.
	var copy = padded.getStruct<Padded>(0);
	copy.value = 9;
	if (copy.value != 9 || padded.getStruct<Padded>(0).value != 0x01020304)
		return 14;
	// Each field's bytes are the Bytes methods' at its offset (the last write, at 13, is over the first).
	var at = 13;
	if (bytes.get(at) != 1 || bytes.get(at + 1) != 0x80 || bytes.getInt64(at + 8) != -1234567890123
		|| bytes.getFloat(at + 16) != 1.5 || bytes.getDouble(at + 24) != -2.25 || bytes.getUInt16(at + 32) != 0x8000
		|| bytes.get(at + 34) != 255 || bytes.getInt32(at + 36) != 0x7FFFFFFF || bytes.getUInt16(at + 40) != 65535
		|| bytes.getInt32(at + 44) != -1 || bytes.getDouble(at + 56) != 12.5)
		return 15;
	// A narrow field reads back with its sign, a Bool as any non-zero byte.
	bytes.set(at, 7);
	bytes.set(at + 1, 0xFF);
	var changed = bytes.getStruct<Mixed>(at);
	if (!changed.flag || changed.tiny != -1)
		return 16;
	bytes.setStruct(0, new Empty());
	bytes.getStruct<Empty>(79);
	bytes.setStruct<UInt16>(0, 40000);
	bytes.setStruct<Bool>(2, true);
	if (bytes.getStruct<UInt16>(0) != 40000 || bytes.getStruct<Int16>(0) != 40000 - 65536 || !bytes.getStruct<Bool>(2))
		return 17;
	return 0;
}

/** The whole range is checked once, before any field: a struct partly outside the bytes is neither read nor written. */
function bounds():Int {
	var bytes = Bytes.alloc(70);
	bytes.fill(0, 70, 0x11);
	var size = Bytes.sizeOf<Mixed>();
	if (!throws(() -> bytes.getStruct<Mixed>(-1)) || !throws(() -> bytes.getStruct<Mixed>(70 - size + 1))
		|| !throws(() -> bytes.getStruct<Mixed>(0x7FFFFFFF)) || !throws(() -> bytes.setStruct(-1, sample()))
		|| !throws(() -> bytes.setStruct(70 - size + 1, sample())) || !throws(() -> bytes.getStruct<Empty>(70)))
		return 21;
	for (index in 0...70)
		if (bytes.get(index) != 0x11)
			return 22;
	bytes.setStruct(70 - size, sample());
	if (!sameMixed(bytes.getStruct<Mixed>(70 - size), sample()))
		return 23;
	return 0;
}

/** Slices of an arena: aligned placement, reads, writes, sub-slices, clearing and bounds. */
function slices():Int {
	var arena = new Arena(4096);
	arena.allocBytes(3, 1);
	var mixed = arena.alloc<Mixed>(2);
	// 3 bytes, padding to 8, two 64-byte values.
	if (mixed.length != 2 || arena.usedBytes() != 8 + 128)
		return 31;
	mixed.set(1, sample());
	if (!sameMixed(mixed.get(1), sample()) || mixed.get(0).count != 0 || mixed.get(0).flag)
		return 32;
	var particles = arena.alloc<Particle>(10);
	for (index in 0...particles.length)
		particles.set(index, new Particle(cast(index, Float32), cast(-index, Float32), index % 2 == 0));
	// A slice of a slice is the same memory.
	var middle = particles.slice(4, 3);
	if (middle.length != 3 || middle.get(0).x != 4 || middle.get(2).y != -6 || middle.get(1).alive)
		return 33;
	middle.set(1, new Particle(50, 60, true));
	if (particles.get(5).x != 50 || !particles.get(5).alive)
		return 34;
	if (!throws(() -> particles.get(10)) || !throws(() -> particles.get(-1)) || !throws(() -> middle.get(3))
		|| !throws(() -> middle.set(-1, new Particle(0, 0, false))) || !throws(() -> particles.slice(8, 3))
		|| !throws(() -> particles.slice(-1, 1)) || !throws(() -> particles.slice(0, -1)))
		return 35;
	middle.clear();
	if (particles.get(5).x != 0 || particles.get(5).alive || particles.get(3).x != 3 || particles.get(7).x != 7)
		return 36;
	// The other views' memory is untouched by the slices' writes.
	if (!sameMixed(mixed.get(1), sample()))
		return 37;
	var empty = particles.slice(10, 0);
	if (empty.length != 0 || !throws(() -> empty.get(0)))
		return 38;
	var flags = arena.alloc<Bool>(5);
	var floats = arena.alloc<Float32>(3);
	var quarter:Float32 = 0.25;
	flags.set(4, true);
	// A typed value, and a literal the parameter's `T = Float32` types.
	floats.set(1, quarter);
	floats.set(2, 0.25);
	if (!flags.get(4) || flags.get(3) || floats.get(1) != 0.25 || floats.get(2) != 0.25 || floats.get(0) != 0)
		return 39;
	var nothing = arena.alloc<Empty>(4);
	nothing.set(3, new Empty());
	if (nothing.length != 4 || !throws(() -> arena.alloc<Particle>(-1))
		|| !throws(() -> arena.alloc<Mixed>(0x7FFFFFFF >> 5)))
		return 40;
	return 0;
}

/** `save`/`restore` and `reset` give the values' memory back, and the next slice reuses it. */
function scopes():Int {
	var arena = new Arena(1024);
	var outer = arena.alloc<Pair16>(4);
	outer.set(0, new Pair16(-7, 7));
	var mark = arena.save();
	var inner = arena.alloc<Padded>(8);
	inner.set(0, new Padded(1, 1000));
	arena.restore(mark);
	var again = arena.alloc<Padded>(8);
	// The same memory again, holding what the ended scope wrote.
	if (again.get(0).value != 1000 || outer.get(0).wide != -7)
		return 41;
	arena.reset();
	var reused = arena.alloc<Pair16>(4);
	if (reused.get(0).wide != -7 || reused.get(0).narrow != 7 || arena.usedBytes() != 16)
		return 43;
	return 0;
}

/** Copies every value of `from` into `to`, in generic code: the slices' methods are made for `T`. */
function copyAll<T>(from:ArenaSlice<T>, to:ArenaSlice<T>):Void
	for (index in 0...from.length)
		to.set(index, from.get(index));

/** A slice passed through generic code reads and writes as it does in concrete code. */
function generic():Int {
	var arena = new Arena(1024);
	var from = arena.alloc<Mixed>(3), to = arena.alloc<Mixed>(3);
	from.set(2, sample());
	copyAll(from, to);
	if (!sameMixed(to.get(2), sample()) || to.get(0).count != 0)
		return 51;
	return 0;
}

/** `value` tagged, as bytes: the layout is that of the instance the generic function is made for. */
function tagged<T:Portable>(value:T):Bytes {
	var bytes = Bytes.alloc(Bytes.sizeOf<Tagged<T>>());
	bytes.setStruct<Tagged<T>>(0, new Tagged<T>(7, value));
	return bytes;
}

/** Generic structs in an arena, in a function that allocates nothing. */
@:noGc function fill(arena:Arena, from:Int):Float {
	var pairs = arena.alloc<Both<Int, Float>>(4), total = 0.0;
	for (index in 0...4)
		pairs.set(index, new Both<Int, Float>(from + index, 0.5));
	for (index in 0...4) {
		var pair = pairs.get(index);
		total += pair.a + pair.b;
	}
	return total;
}

/** A generic struct of flat arguments is flat: each instance has its size, alignment and offsets. */
function genericStructs():Int {
	if (Bytes.sizeOf<Both<Int, Float>>() != 16 || Bytes.sizeOf<Both<UInt8, UInt16>>() != 4
		|| Bytes.alignOf<Both<UInt8, Int64>>() != 8 || Bytes.sizeOf<Both<Particle, UInt8>>() != 16
		|| Bytes.sizeOf<Both<Both<UInt8, Int>, UInt8>>() != 12 || Bytes.sizeOf<Tagged<Pair16>>() != 6)
		return 71;
	var bytes = Bytes.alloc(12);
	bytes.setStruct(0, new Both<Both<UInt8, Int>, Code>(new Both<UInt8, Int>(200, -5), Code.Three));
	var read = bytes.getStruct<Both<Both<UInt8, Int>, Code>>(0);
	if (bytes.get(0) != 200 || bytes.getInt32(4) != -5 || bytes.getInt32(8) != 3 || read.a.a != 200 || read.a.b != -5
		|| read.b != Code.Three)
		return 72;
	var wrapped = tagged(new Pair16(-3, 9));
	if (wrapped.length != 6 || wrapped.get(0) != 7 || wrapped.getStruct<Tagged<Pair16>>(0).value.wide != -3
		|| tagged(1.5).getStruct<Tagged<Float>>(0).value != 1.5)
		return 73;
	bytes.setStruct(0, new Labelled(new Both<UInt8, Int>(1, 70000), 2));
	if (Bytes.sizeOf<Labelled>() != 12 || bytes.getInt32(4) != 70000 || bytes.get(8) != 2
		|| bytes.getStruct<Labelled>(0).both.b != 70000)
		return 75;
	var arena = new Arena(1024);
	if (fill(arena, 10) != 48.0 || arena.usedBytes() != 64)
		return 74;
	// In a slice a struct lies as in `Bytes`: nested ones in place, an enum abstract as its number, neighbours untouched.
	var nested = arena.alloc<Both<Both<UInt8, Int>, Code>>(3), labels = arena.alloc<Labelled>(2);
	nested.set(1, new Both<Both<UInt8, Int>, Code>(new Both<UInt8, Int>(201, -6), Code.Three));
	labels.set(1, new Labelled(new Both<UInt8, Int>(2, 70001), 3));
	var view = nested.asView(), kept = nested.get(1), label = labels.get(1);
	if (view.length != 36 || view.get(12) != 201 || view.getInt32(16) != -6 || view.getInt32(20) != 3
		|| view.getInt32(8) != 0 || view.getInt32(24) != 0 || kept.a.a != 201 || kept.a.b != -6 || kept.b != Code.Three
		|| label.both.a != 2 || label.both.b != 70001 || label.label != 3 || labels.get(0).both.b != 0)
		return 76;
	// The value read is a copy.
	kept.a.b = 1;
	if (nested.get(1).a.b != -6)
		return 77;
	return 0;
}

/** Whether `sizeof` and `alignof` say of `T` what `Bytes` does, in each specialization. */
function agrees<T:Portable>():Bool
	return sizeof<T>() == Bytes.sizeOf<T>() && alignof<T>() == Bytes.alignOf<T>()
		&& sizeof<Both<UInt8, T>>() == Bytes.sizeOf<Both<UInt8, T>>()
		&& alignof<Both<UInt8, T>>() == Bytes.alignOf<Both<UInt8, T>>()
		&& offsetof<Both<UInt8, T>>("b") == Bytes.alignOf<T>();

/** One layout, whoever asks: `sizeof`, `alignof`, `offsetof` and `Bytes`, of generic structs as of others. */
function oneLayout():Int {
	if (sizeof<Both<Int, Float>>() != 16 || sizeof<Both<Int, Float>>() != Bytes.sizeOf<Both<Int, Float>>()
		|| alignof<Both<Int, Float>>() != 8 || alignof<Both<Int, Float>>() != Bytes.alignOf<Both<Int, Float>>()
		|| offsetof<Both<Int, Float>>("a") != 0 || offsetof<Both<Int, Float>>("b") != 8)
		return 81;
	if (sizeof<Tagged<Pair16>>() != 6 || alignof<Tagged<Pair16>>() != 2 || offsetof<Tagged<Pair16>>("value") != 2
		|| sizeof<Labelled>() != 12 || alignof<Labelled>() != 4 || offsetof<Labelled>("label") != 8
		|| sizeof<Both<Labelled, UInt8>>() != 16 || offsetof<Both<Labelled, UInt8>>("b") != 12)
		return 82;
	if (!agrees<Int>() || !agrees<Float>() || !agrees<UInt8>() || !agrees<Pair16>() || !agrees<Mixed>()
		|| !agrees<Empty>() || !agrees<Labelled>() || !agrees<Tagged<Pair16>>() || !agrees<Both<Int, Float>>()
		|| !agrees<Computed>() || !agrees<ComputedOf<Float32>>())
		return 83;
	if (sizeof<Computed>() != 8 || offsetof<Computed>("last") != 4 || sizeof<ComputedOf<Int>>() != 8
		|| offsetof<ComputedOf<Int>>("last") != 4)
		return 84;
	return 0;
}

/** `typeInfo` of a flat generic struct, and of one that holds it, gives the layout `sizeof` and `offsetof` do. */
function described():Int {
	final both = typeInfo<Both<Int, Float>>();
	if (both.size != sizeof<Both<Int, Float>>() || both.alignment != alignof<Both<Int, Float>>()
		|| both.fields.length != 2 || both.fields[0].name != "a" || both.fields[0].type != "Int"
		|| both.fields[0].offset != 0 || both.fields[0].size != 4 || both.fields[1].offset != 8
		|| both.fields[1].size != 8)
		return 101;
	final labelled = typeInfo<Labelled>();
	if (labelled.size != 12 || labelled.alignment != 4 || labelled.fields[1].offset != 8
		|| labelled.fields[0].offset != 0 || labelled.fields[0].size != 8 || labelled.fields[0].alignment != 4
		|| labelled.fields[0].fields.length != 2 || labelled.fields[0].fields[1].offset != 4)
		return 102;
	final tagged = typeInfo<Tagged<Pair16>>();
	if (tagged.size != 6 || tagged.alignment != 2 || tagged.fields[1].offset != 2
		|| tagged.fields[1].fields[1].offset != offsetof<Pair16>("narrow"))
		return 103;
	// Two instances in one description are two records.
	final pair = typeInfo<Both<Both<UInt8, Int>, Both<Float, UInt8>>>();
	if (pair.size != 24 || pair.fields[1].offset != 8 || pair.fields[0].fields[1].offset != 4
		|| pair.fields[1].fields[1].offset != 8 || pair.fields[1].fields[0].type != "Float")
		return 104;
	// One that holds a reference has no layout.
	final text = typeInfo<Both<Int, String>>();
	if (text.size != null || text.alignment != null || text.fields.length != 0)
		return 105;
	return 0;
}

#if !wasm
/** Counts how often a pointer is asked for. */
class Asked {
	public var times:Int = 0;

	final pointer:RawPtr<Both<Int, Float>>;

	public function new(pointer:RawPtr<Both<Int, Float>>)
		this.pointer = pointer;

	public function next():RawPtr<Both<Int, Float>> {
		times++;
		return pointer;
	}
}

/** Raises the second field where `T` is known only to the caller. */
function raise<T>(at:RawPtr<Both<T, Int>>, first:T):T {
	return unsafe {
		at.ref.b += 5;
		at.ref.a = first;
		at.ref.a;
	};
}

/** `RawPtr.ref` reads and writes a field of a generic flat struct where it lies, and no other byte. */
function references():Int {
	final memory = new NativeArena();
	defer memory.dispose();
	unsafe {
		final pairs:RawPtr<Both<Int, Float>> = memory.alloc(2 * sizeof<Both<Int, Float>>());
		pairs.store(new Both<Int, Float>(1, 1.5));
		pairs.offset(1).store(new Both<Int, Float>(2, 2.5));
		pairs.ref.a = 40;
		pairs.offset(1).ref.b = -0.25;
		pairs.ref.b *= 2;
		if (pairs.ref.a != 40 || pairs.ref.b != 3.0 || pairs.load().a != 40 || pairs.load().b != 3.0
			|| pairs.offset(1).ref.a != 2 || pairs.offset(1).load().b != -0.25)
			return 111;
		final asked = new Asked(pairs);
		if (asked.next().ref.a++ != 40 || asked.times != 1 || pairs.ref.a != 41)
			return 112;
		asked.next().ref.a += 2;
		if (asked.times != 2 || pairs.load().a != 43)
			return 113;
		// The value read is a copy.
		final copy:Both<Int, Float> = pairs.ref;
		pairs.ref.a = 7;
		if (copy.a != 43 || copy.b != 3.0)
			return 114;
		final labels:RawPtr<Labelled> = memory.alloc(sizeof<Labelled>());
		labels.store(new Labelled(new Both<UInt8, Int>(1, 2), 3));
		labels.ref.both.b = -70000;
		labels.ref.label = 250;
		if (labels.ref.both.a != 1 || labels.ref.both.b != -70000 || labels.load().both.b != -70000
			|| labels.load().label != 250)
			return 115;
		labels.ref.both = new Both<UInt8, Int>(9, 10);
		if (labels.load().both.a != 9 || labels.load().both.b != 10 || labels.ref.label != 250)
			return 116;
		final tagged:RawPtr<Tagged<Pair16>> = memory.alloc(sizeof<Tagged<Pair16>>());
		tagged.store(new Tagged<Pair16>(3, new Pair16(-300, 8)));
		tagged.ref.value.wide = -301;
		if (tagged.ref.tag != 3 || tagged.ref.value.wide != -301 || tagged.ref.value.narrow != 8)
			return 117;
		final counts:RawPtr<Both<UInt8, Int>> = memory.alloc(sizeof<Both<UInt8, Int>>());
		counts.store(new Both<UInt8, Int>(1, 2));
		final plain:RawPtr<Both<Pair16, Int>> = memory.alloc(sizeof<Both<Pair16, Int>>());
		plain.store(new Both<Pair16, Int>(new Pair16(1, 2), 3));
		if (raise<UInt8>(counts, 200) != 200 || counts.ref.b != 7 || raise(plain, new Pair16(-4, 5)).wide != -4
			|| plain.load().a.narrow != 5 || plain.load().b != 8)
			return 118;
		// A pointer, a Bool and an abstract are fields as any other.
		final links:RawPtr<Both<Bool, RawPtr<Int>>> = memory.alloc(sizeof<Both<Bool, RawPtr<Int>>>());
		final number:RawPtr<Int> = memory.alloc(sizeof<Int>());
		number.store(77);
		links.ref.a = true;
		links.ref.b = number;
		final marks:RawPtr<Both<Meters, Code>> = memory.alloc(sizeof<Both<Meters, Code>>());
		marks.ref.a = new Meters(2.5);
		marks.ref.b = Code.Three;
		if (!links.ref.a || links.ref.b.load() != 77 || marks.ref.a.value() != 2.5 || marks.ref.b != Code.Three)
			return 119;
	}
	return 0;
}

/** Values stored through a `RawPtr` lie where `offsetof` says, one `sizeof` apart. */
function rawPointers():Int {
	final memory = new NativeArena();
	defer memory.dispose();
	unsafe {
		final pairs:RawPtr<Both<Int, Float>> = memory.alloc(3 * sizeof<Both<Int, Float>>());
		for (index in 0...3)
			pairs.offset(index).store(new Both<Int, Float>(index + 1, index + 0.5));
		final second = pairs.byteOffset(sizeof<Both<Int, Float>>());
		final number:RawPtr<Int> = second.castTo();
		final fraction:RawPtr<Float> = second.byteOffset(offsetof<Both<Int, Float>>("b")).castTo();
		if (second.load().a != 2 || second.load().b != 1.5 || number.load() != 2 || fraction.load() != 1.5
			|| pairs.load().b != 0.5 || pairs.offset(2).load().a != 3)
			return 91;
		final labels:RawPtr<Labelled> = memory.alloc(2 * sizeof<Labelled>());
		labels.offset(1).store(new Labelled(new Both<UInt8, Int>(4, -7), 9));
		final label:RawPtr<UInt8> = labels.byteOffset(sizeof<Labelled>() + offsetof<Labelled>("label")).castTo();
		if (labels.offset(1).load().both.b != -7 || label.load() != 9)
			return 92;
		final tagged:RawPtr<Tagged<Pair16>> = memory.alloc(sizeof<Tagged<Pair16>>());
		tagged.store(new Tagged<Pair16>(3, new Pair16(-300, 8)));
		if (tagged.load().tag != 3 || tagged.load().value.wide != -300 || tagged.load().value.narrow != 8)
			return 93;
		// A pointer is flat, as wide as the target's, though no slice or `Bytes` takes it.
		final links:RawPtr<Both<UInt8, RawPtr<Float>>> = memory.alloc(2 * sizeof<Both<UInt8, RawPtr<Float>>>());
		links.offset(1).store(new Both<UInt8, RawPtr<Float>>(6, fraction));
		if (offsetof<Both<UInt8, RawPtr<Float>>>("b") != sizeof<RawPtr<Float>>() || links.offset(1).load().a != 6
			|| links.offset(1).load().b.load() != 1.5)
			return 94;
	}
	return 0;
}
#end

/** One frame of a loop: particles allocated, moved and summed, as a game keeps its scratch state. */
function frame(arena:Arena, round:Int):Float {
	var particles = arena.alloc<Particle>(64);
	for (index in 0...particles.length)
		particles.set(index, new Particle(cast(index, Float32), cast(round, Float32), index % 3 != 0));
	var total = 0.0;
	for (index in 0...particles.length) {
		var particle = particles.get(index);
		if (particle.alive)
			total += particle.x + particle.y;
	}
	arena.reset();
	return total;
}

/** A loop of struct slices allocates nothing from the collector once the arena has its chunks. */
struct Vec3 {
	public var x:Float;
	public var y:Float;
	public var z:Float;

	public function new(x:Float, y:Float, z:Float) {
		this.x = x;
		this.y = y;
		this.z = z;
	}
}

function moveAll(points:ArenaSlice<Vec3>, by:Float):Void
	for (index in 0...points.length) {
		var point = points.get(index);
		points.set(index, new Vec3(point.x + by, point.y - by, point.z * 2.0));
	}

function sumAll(points:ArenaSlice<Vec3>):Float {
	var sum = 0.0;
	for (index in 0...points.length) {
		var point = points.get(index);
		sum += point.x + point.y * 10.0 + point.z * 100.0;
	}
	return sum;
}

/** Loops over structs of several fields, at the start of an arena and part of the way in: each field at its own place, the neighbours left alone. */
function fieldLoops():Int {
	var arena = new Arena(256), all = arena.alloc<Vec3>(40);
	for (index in 0...all.length)
		all.set(index, new Vec3(index, index * 2.0, 1.0));
	var part = all.slice(3, 30);
	moveAll(part, 0.5);
	var expected = 0.0;
	for (index in 3...33)
		expected += (index + 0.5) + (index * 2.0 - 0.5) * 10.0 + 200.0;
	if (sumAll(part) != expected)
		return 90;
	for (index in [0, 2, 33, 39]) {
		var point = all.get(index);
		if (point.x != index || point.y != index * 2.0 || point.z != 1.0)
			return 91;
	}
	var mixed = arena.alloc<Mixed>(9);
	for (index in 0...mixed.length)
		mixed.set(index, sample());
	for (index in 0...mixed.length)
		if (!sameMixed(mixed.get(index), sample()))
			return 92;
	if (!throws(() -> _ = part.get(30)) || !throws(() -> part.set(-1, new Vec3(0, 0, 0))))
		return 93;
	#if !wasm
	if (!throws(() -> _ = sumsPastItsEnd(new Arena(64), 20)))
		return 94;
	#end
	return 0;
}

/** Sums structs of an arena that is gone from the one at `last` on. */
function sumsPastItsEnd(arena:Arena, last:Int):Float {
	var points = arena.alloc<Vec3>(20000), sum = 0.0;
	for (index in 0...100) {
		var point = points.get(index);
		sum += point.x + point.z;
		endAt(arena, index, last);
	}
	return sum;
}

function endAt(arena:Arena, index:Int, last:Int):Void
	if (index == last)
		arena.dispose();

function steadyState():Int {
	var arena = new Arena(4096);
	var total = frame(arena, 0);
	#if !wasm
	var before = std.memory.Collector.allocations();
	#end
	for (round in 1...2000) {
		total += frame(arena, round & 255);
		total += fill(arena, round);
	}
	#if !wasm
	if (std.memory.Collector.allocations() - before != 0)
		return 61;
	#end
	if (total <= 0)
		return 62;
	return 0;
}

function main():Int {
	for (check in [layouts,
		roundTrips,
		bounds,
		slices,
		scopes,
		generic,
		genericStructs,
		oneLayout,
		described,
	#if !wasm
	rawPointers,
		references,
	#end
	fieldLoops,
		steadyState]) {
		var failure = check();
		if (failure != 0)
			return failure;
	}
	return 42;
}
