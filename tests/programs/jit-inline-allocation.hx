class Empty8 {
	public function new() {}
}

@:nullSafety(Off)
class SmallInt16 {
	public var value:Int;

	public function new() {}
}

@:nullSafety(Off)
class Small16 {
	public var a:Float;

	public function new() {}
}

@:nullSafety(Off)
class Small24 {
	public var a:Float;
	public var b:Float;

	public function new() {}
}

@:nullSafety(Off)
class Small32 {
	public var a:Float;
	public var b:Float;
	public var c:Float;

	public function new() {}
}

@:nullSafety(Off)
class Small40 {
	public var a:Float;
	public var b:Float;
	public var c:Float;
	public var d:Float;

	public function new() {}
}

class Links {
	public var next:Null<Links>;
	public var text:Null<String>;

	public function new() {}
}

class Initialized {
	public var x:Float;
	public var y:Float;
	public var partial:Int;
	public var untouched:Null<Links>;

	public inline function new(x:Float, y:Float, partial:Int) {
		this.x = x;
		this.y = y;
		this.partial = partial;
	}
}

@:noInline function checkDefaults(node:Links):Bool {
	std.memory.Collector.collect();
	return node.text == null && node.next == null;
}

@:noInline function initialization():Bool {
	var keep:Array<Initialized> = [];
	var head:Null<Links> = null;
	for (i in 0...4096) {
		var item = new Initialized(i, i + 1, i);
		if (item.untouched != null || item.x != i || item.y != i + 1 || item.partial != i)
			return false;
		var link = new Links();
		link.next = head;
		if (link.text != null || link.next != head)
			return false;
		link.text = "alive";
		item.untouched = link;
		keep.push(item);
		head = link;
		if ((i & 511) == 0) {
			var observed = new Links();
			if (!checkDefaults(observed))
				return false;
			observed.next = link;
			if (observed.next == null || observed.next.text != "alive")
				return false;
		}
	}
	// A cursor that reuses a live slot can still return a correctly initialized
	// object. Check distinct payloads and the full chain after refills and resets.
	std.memory.Collector.collect();
	for (i in 0...keep.length) {
		var index = keep.length - 1 - i;
		var item = keep[index];
		if (item.partial != index || item.untouched != head || head == null || head.text != "alive")
			return false;
		head = head.next;
	}
	if (head != null)
		return false;
	return true;
}

@:noInline function pressure(n:Int):Float {
	var a = 1.0, b = 2.0, c = 3.0, d = 4.0, e = 5.0, f = 6.0;
	var keep:Array<Links> = [];
	for (i in 0...n) {
		var sentinel = a + 0.25;
		var empty = new Empty8();
		var integer = new SmallInt16();
		if (empty == null || integer.value != 0)
			return -3.0;
		integer.value = 42;
		var x = new Small16();
		var y = new Small24();
		var z = new Small32();
		var w = new Small40();
		var link = new Links();
		if (x.a != 0.0 || y.a != 0.0 || y.b != 0.0 || z.a != 0.0 || z.b != 0.0 || z.c != 0.0 || w.a != 0.0 || w.b != 0.0
			|| w.c != 0.0 || w.d != 0.0
			|| link.next != null || link.text != null)
			return -1.0;
		x.a = 42.0;
		y.a = 42.0;
		y.b = 43.0;
		z.a = 42.0;
		z.b = 43.0;
		z.c = 44.0;
		w.a = 42.0;
		w.b = 43.0;
		w.c = 44.0;
		w.d = 45.0;
		a = sentinel + 0.75;
		link.text = "alive";
		if (i < 128) keep.push(link) else keep[i & 127] = link;
		b += 2.0;
		c += 3.0;
		d += 4.0;
		e += 5.0;
		f += 6.0;
	}
	for (link in keep)
		if (link.text != "alive")
			return -2.0;
	return a + b + c + d + e + f;
}

function main():Int {
	if (!initialization()) return 4;
	var result = pressure(20000);
	if (result != 420021.0)
		return 1;
	var caught = false;
	var live = new Links();
	live.text = "live";
	try {
		if (pressure(1000) != 21021.0)
			return 2;
		throw "expected";
	} catch (e:Dynamic) {
		caught = true;
	}
	return caught && live.text == "live" ? 42 : 3;
}
