// Accessor (`get`, `set`, `dynamic`, `never`, `null`) fields in structures: classes, subclasses, interfaces, polymorphic arrays,
// compound assignments, postfix/prefix increments, covariance/contravariance, optional accessor fields, generics, Dynamic views,
// and structure switch patterns match Haxe 4.3.7.
typedef Readable = {
	var x(get, never):Int;
};

typedef ReadNull = {
	var x(get, null):Int;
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

typedef WriteNull = {
	var sink(null, set):Int;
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

typedef OptReadable = {
	var a:Int;
	var ?x(get, never):Int;
};

typedef IntBoxView = {
	var value(get, set):Int;
};

enum MaybeReadable {
	None;
	Some(r:Readable);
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

class Box<T> {
	var _value:T;

	public var value(get, set):T;

	public function new(v:T)
		_value = v;

	function get_value():T
		return _value;

	function set_value(v:T):T
		return _value = v;
}

class Main {
	static var evals = 0;

	static function pick(s:ReadWrite):ReadWrite {
		evals++;
		return s;
	}

	static function pickDefSet(s:DefaultSet):DefaultSet {
		evals++;
		return s;
	}

	static function sumReadable(items:Array<Readable>):Int {
		var total = 0;
		for (item in items)
			total += item.x;
		return total;
	}

	static function takeReadable(f:Readable->Int, s:{var x(get, set):Int;
	}):Int return f(s);

	static function main() {
		var meter = new Meter(5);
		var r:Readable = meter;
		var rn:ReadNull = meter;
		var rw:ReadWrite = meter;
		var gd:GetDefault = meter;
		var ds:DefaultSet = meter;
		var wo:WriteOnly = meter;
		var wn:WriteNull = meter;
		var dp:DynProp = meter;

		Sys.println(r.x + "," + rn.x + "," + (r == meter) + "," + Std.isOfType(r, Meter));
		var setRet = (rw.y = 10);
		Sys.println(setRet + "," + rw.y);
		rw.y += 3;
		Sys.println(rw.y);
		var oldY = rw.y++;
		var preY = ++rw.y;
		Sys.println(oldY + "," + preY + "," + rw.y);

		// Receiver evaluated once in compound assignment and postfix increment.
		evals = 0;
		pick(rw).y += 2;
		var pOld = pick(rw).y++;
		Sys.println(evals + "," + pOld + "," + rw.y);

		// (get, default) and (default, set)
		Sys.println(gd.w + "," + (gd.w = 20) + "," + gd.w);
		gd.w += 5;
		var oldW = gd.w++;
		Sys.println(oldW + "," + gd.w);

		evals = 0;
		Sys.println(ds.z + "," + (ds.z = 7) + "," + ds.z);
		ds.z += 3;
		var oldZ = pickDefSet(ds).z++;
		Sys.println(evals + "," + oldZ + "," + ds.z);

		// (never, set), (null, set), (dynamic, dynamic)
		var s1 = (wo.sink = 9);
		var s2 = (wn.sink = 12);
		Sys.println(s1 + "," + s2 + "," + meter.lastSink);
		dp.d = 40;
		Sys.println(dp.d);

		// Subclass overrides
		var sub:Meter = new BoostedMeter(3);
		var subR:Readable = sub;
		var subRW:ReadWrite = sub;
		Sys.println(subR.x + "," + (subRW.y = 4) + "," + subRW.y);

		// Polymorphic array & array variance & function variance
		var mixed:Array<Readable> = [new Meter(2), new Counter(15), new BoostedMeter(1)];
		Sys.println(sumReadable(mixed));
		var counters:Array < {
			var x(get, set):Int;
		} > = [new Counter(7), new Counter(8)];
		Sys.println(sumReadable(counters));
		Sys.println(takeReadable(item -> item.x * 3, new Counter(6)));

		// Interface -> structure
		var impl = new Impl();
		var iface:IProp = impl;
		var iRW:ReadWrite = iface;
		var iDS:DefaultSet = iface;
		var iGD:GetDefault = iface;
		var iWO:WriteOnly = iface;
		Sys.println(iRW.y + "," + (iRW.y = 10) + "," + iRW.y);
		iDS.z = 5;
		iGD.w = 20;
		iWO.sink = 33;
		Sys.println(iDS.z + "," + iGD.w + "," + impl.sunk);

		// Covariance and contravariance
		var fr:FloatReadable = new Meter(21);
		Sys.println(fr.x + 0.5);
		var br:BaseReadable = new Kennel();
		Sys.println(br.pet.kind);
		var shelter = new Shelter();
		var sw:SubWritable = shelter;
		sw.pet = new Dog();
		Sys.println(shelter.kept);

		// Optional accessor field on literal
		var optLit:OptReadable = {a: 11};
		Sys.println(optLit.a);

		// Generic class -> accessor structure
		var ib:IntBoxView = new Box<Int>(42);
		Sys.println(ib.value + "," + (ib.value = 99) + "," + ib.value);

		// Dynamic -> accessor structure (class instance and dynamic object with get_x)
		var dynClass:Dynamic = new Counter(123);
		var fromDyn:Readable = dynClass;
		Sys.println(fromDyn.x);
		var dynAnon:Dynamic = {get_x: () -> 456};
		var fromAnon:Readable = dynAnon;
		Sys.println(fromAnon.x);

		// Structure switch & enum payload switch
		var swRes = switch (new Counter(42):Readable) {
			case {x: 42}: "hit";
			case {x: other}: "miss:" + other;
		};
		var enumRes = switch (Some(new Counter(77))) {
			case Some({x: v}): v;
			case None: 0;
		};
		Sys.println(swRes + "," + enumRes);
	}
}
