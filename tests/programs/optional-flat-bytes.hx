import std.bytes.Bytes;
import std.memory.Arena;

enum abstract Kind(UInt8) {
	var One = 1;
	var Two = 2;
}

@:flat @:portable struct Rect {
	public var x:Float32;
	public var y:Float32;
	public var w:Float32;
	public var h:Float32;

	public function new(x:Float32, y:Float32, w:Float32, h:Float32) {
		this.x = x;
		this.y = y;
		this.w = w;
		this.h = h;
	}
}

@:flat @:portable struct InnerOpt {
	public var value:Null<Int>;

	public function new(value:Null<Int>) {
		this.value = value;
	}
}

@:flat @:portable struct OuterOpt {
	public var inner:Null<InnerOpt>;

	public function new(inner:Null<InnerOpt>) {
		this.inner = inner;
	}
}

@:flat @:portable struct Node {
	public var tag:UInt8;
	public var bounds:Null<Rect>;
	public var count:Null<Int>;
	public var weight:Null<Float>;
	public var tiny:Null<UInt8>;
	public var flag:Null<Bool>;
	public var kind:Null<Kind>;

	public function new(tag:UInt8, bounds:Null<Rect>, count:Null<Int>, weight:Null<Float>, tiny:Null<UInt8>,
			flag:Null<Bool>, kind:Null<Kind>) {
		this.tag = tag;
		this.bounds = bounds;
		this.count = count;
		this.weight = weight;
		this.tiny = tiny;
		this.flag = flag;
		this.kind = kind;
	}
}

struct Box<T> {
	public var tag:UInt8;
	public var item:Null<T>;

	public function new(tag:UInt8, item:Null<T>) {
		this.tag = tag;
		this.item = item;
	}
}

function allZero(bytes:Bytes, start:Int, len:Int):Bool {
	for (i in start...start + len)
		if (bytes.get(i) != 0)
			return false;
	return true;
}

function genericRoundTrip<T:Portable>(value:Null<T>):Null<T> {
	var buf = Bytes.alloc(Bytes.sizeOf<Null<T>>());
	buf.fill(0, buf.length, 0xFF);
	buf.setStruct<Null<T>>(0, value);
	return buf.getStruct<Null<T>>(0);
}

function main():Int {
	// 1. Canonical C layout sizes, alignments, and offsets.
	if (Bytes.sizeOf<Null<UInt8>>() != 2 || Bytes.alignOf<Null<UInt8>>() != 1
		|| Bytes.sizeOf<Null<Bool>>() != 2 || Bytes.alignOf<Null<Bool>>() != 1
		|| Bytes.sizeOf<Null<Int16>>() != 4 || Bytes.alignOf<Null<Int16>>() != 2
		|| Bytes.sizeOf<Null<Int>>() != 8 || Bytes.alignOf<Null<Int>>() != 4
		|| Bytes.sizeOf<Null<Float32>>() != 8 || Bytes.alignOf<Null<Float32>>() != 4
		|| Bytes.sizeOf<Null<Float>>() != 16 || Bytes.alignOf<Null<Float>>() != 8
		|| Bytes.sizeOf<Null<Int64>>() != 16 || Bytes.alignOf<Null<Int64>>() != 8
		|| Bytes.sizeOf<Null<Rect>>() != 20 || Bytes.alignOf<Null<Rect>>() != 4
		|| Bytes.sizeOf<OuterOpt>() != 12 || Bytes.alignOf<OuterOpt>() != 4
		|| Bytes.sizeOf<Box<Rect>>() != 24 || Bytes.alignOf<Box<Rect>>() != 4)
		return 1;
	if (sizeof<Null<Rect>>() != 20 || alignof<Null<Rect>>() != 4
		|| sizeof<Node>() != Bytes.sizeOf<Node>() || alignof<Node>() != Bytes.alignOf<Node>()
		|| offsetof<Node>("bounds") != 4 || offsetof<Node>("count") != 24 || offsetof<Node>("weight") != 32)
		return 2;

	// 2. Standalone Null<Rect> byte layout: absent payload + padding must be zeroed over dirty bytes.
	var rectBuf = Bytes.alloc(20);
	rectBuf.fill(0, 20, 0xFF);
	rectBuf.setStruct<Null<Rect>>(0, null);
	if (!allZero(rectBuf, 0, 20))
		return 3;
	if (rectBuf.getStruct<Null<Rect>>(0) != null)
		return 4;

	rectBuf.fill(0, 20, 0xAA);
	var r = new Rect(1.5, -2.25, 10.0, 20.5);
	rectBuf.setStruct<Null<Rect>>(0, r);
	if (rectBuf.get(0) != 1 || rectBuf.get(1) != 0 || rectBuf.get(2) != 0 || rectBuf.get(3) != 0)
		return 5;
	var rRead = rectBuf.getStruct<Null<Rect>>(0);
	if (rRead == null || rRead.x != 1.5 || rRead.y != -2.25 || rRead.w != 10.0 || rRead.h != 20.5)
		return 6;
	// Overwriting present -> absent must zero all 20 bytes so byte-for-byte comparison matches fresh null.
	rectBuf.setStruct<Null<Rect>>(0, null);
	var freshNull = Bytes.alloc(20);
	freshNull.setStruct<Null<Rect>>(0, null);
	if (!allZero(rectBuf, 0, 20) || rectBuf.compare(freshNull) != 0)
		return 7;

	// 3. Optional scalars: Null<Bool>, Null<Int>, Null<Float>, Null<Int64>, Null<Kind>.
	var boolBuf = Bytes.alloc(6);
	boolBuf.fill(0, 6, 0xFF);
	boolBuf.setStruct<Null<Bool>>(0, null);
	boolBuf.setStruct<Null<Bool>>(2, false);
	boolBuf.setStruct<Null<Bool>>(4, true);
	if (boolBuf.get(0) != 0 || boolBuf.get(1) != 0 || boolBuf.get(2) != 1 || boolBuf.get(3) != 0
		|| boolBuf.get(4) != 1 || boolBuf.get(5) != 1)
		return 8;
	if (boolBuf.getStruct<Null<Bool>>(0) != null || boolBuf.getStruct<Null<Bool>>(2) != false
		|| boolBuf.getStruct<Null<Bool>>(4) != true)
		return 9;

	var intBuf = Bytes.alloc(16);
	intBuf.fill(0, 16, 0xFF);
	intBuf.setStruct<Null<Int>>(0, null);
	intBuf.setStruct<Null<Int>>(8, -123456);
	if (!allZero(intBuf, 0, 8) || intBuf.get(8) != 1 || !allZero(intBuf, 9, 3) || intBuf.getInt32(12) != -123456)
		return 10;
	if (intBuf.getStruct<Null<Int>>(0) != null || intBuf.getStruct<Null<Int>>(8) != -123456)
		return 11;

	var f64Buf = Bytes.alloc(32);
	f64Buf.fill(0, 32, 0xFF);
	f64Buf.setStruct<Null<Float>>(0, null);
	f64Buf.setStruct<Null<Float>>(16, -3.5);
	if (!allZero(f64Buf, 0, 16) || f64Buf.get(16) != 1 || !allZero(f64Buf, 17, 7) || f64Buf.getDouble(24) != -3.5)
		return 12;
	if (f64Buf.getStruct<Null<Float>>(0) != null || f64Buf.getStruct<Null<Float>>(16) != -3.5)
		return 13;

	// 4. Nested struct with multiple optional fields (both absent and present) + Bytes.ofStructs.
	var presentNode = new Node(7, r, 99, 2.5, 200, true, Kind.Two);
	var absentNode = new Node(9, null, null, null, null, null, null);
	var nodeBytes = Bytes.ofStructs([presentNode, absentNode]);
	var stride = Bytes.sizeOf<Node>();
	if (nodeBytes.length != stride * 2)
		return 14;
	var n0 = nodeBytes.getStruct<Node>(0), n1 = nodeBytes.getStruct<Node>(stride);
	if (n0.tag != 7 || n0.bounds == null || n0.bounds.w != 10.0 || n0.count != 99 || n0.weight != 2.5
		|| n0.tiny != 200 || n0.flag != true || n0.kind != Kind.Two)
		return 15;
	if (n1.tag != 9 || n1.bounds != null || n1.count != null || n1.weight != null || n1.tiny != null
		|| n1.flag != null || n1.kind != null)
		return 16;
	// Verify absent optional payload slices inside absentNode are completely zeroed.
	if (!allZero(nodeBytes, stride + offsetof<Node>("bounds"), 20)
		|| !allZero(nodeBytes, stride + offsetof<Node>("count"), 8)
		|| !allZero(nodeBytes, stride + offsetof<Node>("weight"), 16))
		return 17;

	// 5. Doubly nested optionals: OuterOpt(null), OuterOpt(InnerOpt(null)), OuterOpt(InnerOpt(42)).
	var nestedBuf = Bytes.alloc(36);
	nestedBuf.fill(0, 36, 0xFF);
	nestedBuf.setStruct(0, new OuterOpt(null));
	nestedBuf.setStruct(12, new OuterOpt(new InnerOpt(null)));
	nestedBuf.setStruct(24, new OuterOpt(new InnerOpt(42)));
	if (!allZero(nestedBuf, 0, 12))
		return 18;
	if (nestedBuf.get(12) != 1 || !allZero(nestedBuf, 13, 11))
		return 19;
	if (nestedBuf.get(24) != 1 || nestedBuf.get(28) != 1 || nestedBuf.getInt32(32) != 42)
		return 20;
	var o0 = nestedBuf.getStruct<OuterOpt>(0),
		o1 = nestedBuf.getStruct<OuterOpt>(12),
		o2 = nestedBuf.getStruct<OuterOpt>(24);
	if (o0.inner != null || o1.inner == null || o1.inner.value != null || o2.inner == null || o2.inner.value != 42)
		return 21;

	// 6. Generic struct & generic function specialization + Arena slice.
	var g0 = genericRoundTrip<Rect>(null), g1 = genericRoundTrip<Rect>(r);
	if (g0 != null || g1 == null || g1.h != 20.5)
		return 22;
	var g2 = genericRoundTrip<Int>(null), g3 = genericRoundTrip<Int>(55);
	if (g2 != null || g3 != 55)
		return 23;
	var arena = new Arena(256);
	var rectSlice = arena.alloc<Null<Rect>>(2);
	rectSlice.set(0, r);
	rectSlice.set(1, null);
	var rs0 = rectSlice.get(0), rs1 = rectSlice.get(1);
	if (rs0 == null || rs0.x != 1.5 || rs1 != null)
		return 24;
	arena.dispose();

	// 7. typeInfo<Node>() reflects flat, portable, size, alignment.
	var info = typeInfo<Node>();
	if (!info.flat || !info.portable || info.size != stride || info.alignment != 8)
		return 25;

	return 42;
}
