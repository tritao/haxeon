import runtime.memory.NativeArena;
import runtime.memory.NativeSpan;
import runtime.memory.RawPtr;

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

@:flat @:portable struct Node {
	public var tag:UInt8;
	public var bounds:Null<Rect>;
	public var count:Null<Int>;
	public var weight:Null<Float>;

	public function new(tag:UInt8, bounds:Null<Rect>, count:Null<Int>, weight:Null<Float>) {
		this.tag = tag;
		this.bounds = bounds;
		this.count = count;
		this.weight = weight;
	}
}

unsafe function roundTrip<T>(pointer:RawPtr<T>, value:T):T {
	pointer.store(value);
	return pointer.load();
}

unsafe function fillBytes(ptr:RawPtr<UInt8>, count:Int, byteVal:UInt8):Void {
	for (i in 0...count)
		ptr.byteOffset(i).store(byteVal);
}

unsafe function allZeroBytes(ptr:RawPtr<UInt8>, count:Int):Bool {
	for (i in 0...count)
		if (ptr.byteOffset(i).load() != 0)
			return false;
	return true;
}

function main():Int {
	if (sizeof<Null<Rect>>() != 20 || alignof<Null<Rect>>() != 4
		|| sizeof<Null<Int>>() != 8 || alignof<Null<Int>>() != 4
		|| sizeof<Node>() != 48 || alignof<Node>() != 8
		|| offsetof<Node>("bounds") != 4 || offsetof<Node>("count") != 24 || offsetof<Node>("weight") != 32)
		return 1;

	var arena = new NativeArena(512);
	unsafe {
		// 1. RawPtr<Null<Rect>>: absent zeroes all 20 bytes over 0xFF, present sets present=1 + zero pad + payload.
		var optRectPtr:RawPtr<Null<Rect>> = arena.alloc(2);
		var optRectBytes:RawPtr<UInt8> = optRectPtr.castTo();
		fillBytes(optRectBytes, 40, 0xFF);
		optRectPtr.store(null);
		if (!allZeroBytes(optRectBytes, 20) || optRectPtr.load() != null)
			return 2;

		var r = new Rect(1.5, -2.5, 8.0, 16.0);
		var loadedRect = roundTrip<Null<Rect>>(optRectPtr, r);
		if (loadedRect == null || loadedRect.x != 1.5 || loadedRect.y != -2.5 || loadedRect.w != 8.0
			|| loadedRect.h != 16.0)
			return 3;
		if (optRectBytes.byteOffset(0).load() != 1 || optRectBytes.byteOffset(1).load() != 0
			|| optRectBytes.byteOffset(2).load() != 0 || optRectBytes.byteOffset(3).load() != 0)
			return 4;
		// Overwrite present -> absent: all 20 bytes must be zeroed.
		optRectPtr.store(null);
		if (!allZeroBytes(optRectBytes, 20) || optRectPtr.load() != null)
			return 5;

		// Second slot via offset + NativeSpan<Null<Rect>>.
		optRectPtr.offset(1).store(new Rect(3.0, 4.0, 5.0, 6.0));
		var rectSpan = new NativeSpan<Null<Rect>>(optRectPtr, 2);
		var s0 = rectSpan.get(0), s1 = rectSpan.get(1);
		if (s0 != null || s1 == null || s1.x != 3.0 || s1.h != 6.0)
			return 6;

		// 2. RawPtr<Null<Int>> round-trip and zeroing.
		var optIntPtr:RawPtr<Null<Int>> = arena.alloc(2);
		var optIntBytes:RawPtr<UInt8> = optIntPtr.castTo();
		fillBytes(optIntBytes, 16, 0xFF);
		optIntPtr.store(null);
		optIntPtr.offset(1).store(-777);
		if (!allZeroBytes(optIntBytes, 8) || optIntPtr.load() != null || optIntPtr.offset(1).load() != -777)
			return 7;
		if (optIntBytes.byteOffset(8).load() != 1 || !allZeroBytes(optIntBytes.byteOffset(9), 3))
			return 8;

		// 3. RawPtr<Node> + RawPtr.ref field mutations (including optional struct & optional scalar fields).
		var nodePtr:RawPtr<Node> = arena.alloc(2);
		var nodeBytes:RawPtr<UInt8> = nodePtr.castTo();
		fillBytes(nodeBytes, 96, 0xFF);
		var n0 = new Node(5, r, 123, 4.25);
		var n1 = new Node(8, null, null, null);
		nodePtr.store(n0);
		nodePtr.offset(1).store(n1);
		var loaded0 = nodePtr.load(), loaded1 = nodePtr.offset(1).load();
		if (loaded0.tag != 5 || loaded0.bounds == null || loaded0.bounds.w != 8.0 || loaded0.count != 123
			|| loaded0.weight != 4.25)
			return 9;
		if (loaded1.tag != 8 || loaded1.bounds != null || loaded1.count != null || loaded1.weight != null)
			return 10;
		if (!allZeroBytes(nodeBytes.byteOffset(48 + 4), 20)
			|| !allZeroBytes(nodeBytes.byteOffset(48 + 24), 8)
			|| !allZeroBytes(nodeBytes.byteOffset(48 + 32), 16))
			return 11;

		// Mutate fields through RawPtr.ref in place!
		nodePtr.ref.tag = 99;
		nodePtr.ref.count = null;
		nodePtr.ref.bounds = null;
		nodePtr.ref.weight = -9.5;
		var afterRef = nodePtr.load();
		if (afterRef.tag != 99 || afterRef.bounds != null || afterRef.count != null || afterRef.weight != -9.5)
			return 12;
		if (!allZeroBytes(nodeBytes.byteOffset(4), 20) || !allZeroBytes(nodeBytes.byteOffset(24), 8))
			return 13;

		nodePtr.ref.bounds = new Rect(7.0, 8.0, 9.0, 10.0);
		nodePtr.ref.count = 42;
		var nodeSpan = new NativeSpan<Node>(nodePtr, 2);
		var sp0 = nodeSpan.get(0);
		if (sp0.bounds == null || sp0.bounds.x != 7.0 || sp0.bounds.h != 10.0 || sp0.count != 42
			|| sp0.weight != -9.5)
			return 14;
	}

	arena.dispose();
	return 42;
}
