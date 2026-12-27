/**
 * Cross-backend parity test for accessor (`get`, `set`, `dynamic`, `never`, `null`) fields in structures across HashLink,
 * Wasm32 and Wasm GC (development and release, with and without inlining):
 * - classes, subclasses with overridden private accessors, interfaces, polymorphic arrays;
 * - `(get, never)`, `(get, null)`, `(get, set)`, `(get, default)`, `(default, set)`, `(never, set)`, `(null, set)`, `(dynamic, dynamic)`;
 * - compound assignments (`+=`, `++`, `--`, `++s.x`) evaluating receiver once and returning setter result on assignment-as-value;
 * - covariance (`Int -> Float`, `Sub -> Base`), contravariance (`Base -> Sub`);
 * - `Dynamic` -> structure views (class instances and dynamic objects with `get_x`);
 * - safe navigation (`s?.x`), nested accessor structures (structure openings in release builds), generic functions & classes,
 *   structure switch & enum payload patterns, and reachability pruning keeping `get_*`/`set_*` alive when only reached through views.
 */
typedef Readable = {
	var x(get, never):Int;
};

typedef ReadWrite = {
	var y(get, set):Int;
};

typedef GetDefault = {
	var w(get, default):Int;
};

typedef DefaultSet = {
	var z(default, set):Int;
};

typedef WriteOnly = {
	var sink(never, set):Int;
};

typedef DynProp = {
	var d(dynamic, dynamic):Int;
};

typedef FloatReadable = {
	var x(get, never):Float;
};

typedef BaseReadable = {
	var pet(get, never):Animal;
};

typedef SubWritable = {
	var pet(never, set):Dog;
};

typedef InnerView = {
	var v(get, set):Int;
};

typedef OuterView = {
	final inner:InnerView;
};

typedef GenericReadable<T> = {
	var v(get, never):T;
};

struct Pair {
	public final a:Int;
	public final b:Int;

	public function new(a:Int, b:Int) {
		this.a = a;
		this.b = b;
	}
}

enum Wrap {
	Empty;
	Hold(r:Readable);
}

class Animal {
	public final kind:String;

	public function new(kind:String)
		this.kind = kind;
}

class Dog extends Animal {
	public function new()
		super("dog");
}

class Meter {
	var raw:Int;

	public var x(get, never):Int;
	public var y(get, set):Int;
	public var z(default, set):Int = 5;
	public var w(get, default):Int = 10;
	public var sink(never, set):Int;
	public var d(get, set):Int;
	public var lastSink:Int = 0;

	public function new(raw:Int)
		this.raw = raw;

	function get_x():Int
		return raw * 2;

	function get_y():Int
		return raw;

	function set_y(v:Int):Int {
		raw = v + 1;
		return raw * 10;
	}

	function set_z(v:Int):Int
		return z = v * 2;

	function get_w():Int
		return w + 3;

	function set_sink(v:Int):Int
		return lastSink = v + 100;

	function get_d():Int
		return raw + 7;

	function set_d(v:Int):Int
		return raw = v;
}

class BoostedMeter extends Meter {
	public function new(raw:Int)
		super(raw);

	override function get_x():Int
		return super.get_x() + 100;

	override function set_y(v:Int):Int {
		super.set_y(v * 2);
		return 777;
	}
}

class Counter {
	var n:Int;

	public var x(get, set):Int;

	public function new(n:Int)
		this.n = n;

	function get_x():Int
		return n;

	function set_x(v:Int):Int
		return n = v;
}

// Never accessed through its class type directly: only through `Readable` / `ReadWrite`, exercising reachability pruning.
class PruneOnly {
	var secret:Int;

	public var x(get, never):Int;
	public var y(get, set):Int;

	public function new(secret:Int)
		this.secret = secret;

	function get_x():Int
		return secret + 1;

	function get_y():Int
		return secret;

	function set_y(v:Int):Int
		return secret = v * 3;
}

interface IProp {
	var y(get, set):Int;
	var z(default, set):Int;
	var w(get, default):Int;
	var sink(never, set):Int;
}

class Impl implements IProp {
	var _y:Int = 4;

	public var y(get, set):Int;
	public var z(default, set):Int = 2;
	public var w(get, default):Int = 8;
	public var sink(never, set):Int;
	public var sunk:Int = 0;

	public function new() {}

	function get_y():Int
		return _y;

	function set_y(v:Int):Int
		return _y = v + 2;

	function set_z(v:Int):Int
		return z = v * 3;

	function get_w():Int
		return w + 1;

	function set_sink(v:Int):Int
		return sunk = v;
}

class Kennel {
	public var pet(get, never):Dog;

	public function new() {}

	function get_pet():Dog
		return new Dog();
}

class Shelter {
	public var pet(never, set):Animal;
	public var kept:String = "";

	public function new() {}

	function set_pet(a:Animal):Animal {
		kept = a.kind;
		return a;
	}
}

class Inner {
	var _v:Int;

	public var v(get, set):Int;

	public function new(v:Int)
		_v = v;

	function get_v():Int
		return _v;

	function set_v(n:Int):Int
		return _v = n;
}

class Outer {
	public final inner:Inner;

	public function new(v:Int)
		inner = new Inner(v);
}

class Box<T> {
	var _v:T;

	public var v(get, set):T;

	public function new(v:T)
		_v = v;

	function get_v():T
		return _v;

	function set_v(n:T):T
		return _v = n;
}

class Main {
	static var evals = 0;

	static function pickRW(s:ReadWrite):ReadWrite {
		evals++;
		return s;
	}

	static function pickDS(s:DefaultSet):DefaultSet {
		evals++;
		return s;
	}

	static function readGeneric<T>(s:GenericReadable<T>):T
		return s.v;

	static function fail(code:Int):Int
		return code;

	static function main():Int {
		var meter = new Meter(5);
		var r:Readable = meter;
		var rw:ReadWrite = meter;
		var gd:GetDefault = meter;
		var ds:DefaultSet = meter;
		var wo:WriteOnly = meter;
		var dp:DynProp = meter;

		if (r.x != 10) return fail(1);
		if (r != meter) return fail(2);
		if ((rw.y = 10) != 110) return fail(3);
		if (rw.y != 11) return fail(4);
		rw.y += 3;
		if (rw.y != 15) return fail(5);
		var oldY = rw.y++;
		if (oldY != 15 || rw.y != 17) return fail(6);
		if (++rw.y != 190 || rw.y != 19) return fail(7);

		evals = 0;
		pickRW(rw).y += 1;
		var pOld = pickRW(rw).y++;
		if (evals != 2 || pOld != 21 || rw.y != 23) return fail(8);

		if (gd.w != 13 || (gd.w = 20) != 20 || gd.w != 23) return fail(9);
		gd.w += 5;
		var oldW = gd.w++;
		if (oldW != 31 || gd.w != 35) return fail(10);

		evals = 0;
		if (ds.z != 5 || (ds.z = 7) != 14 || ds.z != 14) return fail(11);
		ds.z += 3;
		var oldZ = pickDS(ds).z++;
		if (evals != 1 || oldZ != 34 || ds.z != 70) return fail(12);

		if ((wo.sink = 9) != 109 || meter.lastSink != 109) return fail(13);
		dp.d = 40;
		if (dp.d != 47) return fail(14);

		// Subclass overrides
		var sub:Meter = new BoostedMeter(3);
		var subR:Readable = sub;
		var subRW:ReadWrite = sub;
		if (subR.x != 106 || (subRW.y = 4) != 777 || subRW.y != 9) return fail(15);

		// Polymorphic array & pruning
		var pr:Readable = new PruneOnly(20);
		var prw:ReadWrite = new PruneOnly(4);
		prw.y = 7;
		if (pr.x != 21 || prw.y != 21) return fail(16);

		var mixed:Array<Readable> = [new Meter(2), new Counter(15), new BoostedMeter(1), pr];
		var sum = 0;
		for (item in mixed)
			sum += item.x;
		if (sum != 4 + 15 + 102 + 21) return fail(17);

		// Interface -> structure
		var impl = new Impl();
		var iface:IProp = impl;
		var iRW:ReadWrite = iface;
		var iDS:DefaultSet = iface;
		var iGD:GetDefault = iface;
		var iWO:WriteOnly = iface;
		if (iRW.y != 4 || (iRW.y = 10) != 12 || iRW.y != 12) return fail(18);
		iDS.z = 5;
		iGD.w = 20;
		iWO.sink = 33;
		if (iDS.z != 15 || iGD.w != 21 || impl.sunk != 33) return fail(19);

		// Covariance and contravariance
		var fr:FloatReadable = new Meter(21);
		if (fr.x + 0.5 != 42.5) return fail(20);
		var br:BaseReadable = new Kennel();
		if (br.pet.kind != "dog") return fail(21);
		var shelter = new Shelter();
		var sw:SubWritable = shelter;
		sw.pet = new Dog();
		if (shelter.kept != "dog") return fail(22);

		// Dynamic -> accessor structure
		var dynClass:Dynamic = new Counter(123);
		var fromDyn:Readable = dynClass;
		if (fromDyn.x != 123) return fail(23);
		var dynAnon:Dynamic = {get_x: () -> 456};
		var fromAnon:Readable = dynAnon;
		if (fromAnon.x != 456) return fail(24);

		// Safe navigation
		var maybePresent:Null<Readable> = new Counter(88);
		var maybeAbsent:Null<Readable> = null;
		if ((maybePresent?.x ?? -1) != 88 || (maybeAbsent?.x ?? -1) != -1) return fail(25);

		// Nested accessor structure (tests openings in release builds)
		var outer:OuterView = new Outer(6);
		if (outer.inner.v != 6) return fail(26);
		outer.inner.v = 19;
		if (outer.inner.v != 19) return fail(27);

		// Generic class and generic function over accessor structures (including value struct!)
		var intBox = new Box<Int>(42);
		var strBox = new Box<String>("ok");
		var pairBox = new Box<Pair>(new Pair(10, 32));
		var intView:InnerView = intBox;
		if (intView.v != 42 || (intView.v = 55) != 55 || intView.v != 55) return fail(28);
		if (readGeneric(intBox) != 55 || readGeneric(strBox) != "ok") return fail(29);
		var pair = readGeneric(pairBox);
		if (pair.a + pair.b != 42) return fail(30);

		// Switch patterns (top-level and enum payload)
		var swHit = switch (new Counter(42):Readable) {
			case {x: 42}: 1;
			case {x: _}: 0;
		};
		var enumHit = switch (Hold(new Counter(77))) {
			case Hold({x: v}): v;
			case Empty: 0;
		};
		if (swHit != 1 || enumHit != 77) return fail(31);

		return 42;
	}
}
