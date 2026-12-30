// The value of an assignment used as an expression, as Haxe gives it: the result of the setter where a property's setter stores
// it (`=`, `+=`, `++x`, `--x`; `x++` is the old value), else the value stored, converted to the target's type.
class Item {
	public var p(get, set):Int;
	var store = 0;
	public var readOnlyGetter(get, default):Int = 0;
	public var hidden(null, default):Int = 0;
	public var ratio:Float = 0;
	public var plain = 0;

	public function new() {}

	function get_p() {
		println("get p");
		return store;
	}

	function set_p(v:Int) {
		println("set p " + v);
		store = v;
		return v * 10;
	}

	function get_readOnlyGetter() {
		println("get readOnlyGetter");
		return 99;
	}

	public function inside() {
		println(p = 4);
		println(this.p = 5);
		println(p += 1);
		println(++p);
		println(--this.p);
		println(plain = 8);
	}

	public static var s(get, set):Int;
	static var sstore = 0;

	static function get_s() {
		println("get s");
		return sstore;
	}

	static function set_s(v:Int) {
		println("set s " + v);
		sstore = v;
		return v * 100;
	}

	public static function insideStatic() {
		println(s = 2);
		println(s -= 1);
		println(++s);
	}
}

abstract Meters(Array<Int>) {
	public var value(get, set):Int;

	public inline function new() this = [0];

	function get_value() return this[0];

	function set_value(v:Int) {
		this[0] = v;
		return v + 1000;
	}
}

class Main {
	static var made = 0;

	static function make(item:Item):Item {
		made++;
		return item;
	}

	static function main() {
		var o = new Item();
		println(o.p = 3);
		println(o.p += 2);
		println(++o.p);
		println(--o.p);
		println(o.p++);
		println(o.p--);
		var chained = o.p = 7;
		println(chained);
		println(make(o).p = 2);
		println(make(o).p += 2);
		println(++make(o).p);
		println(made);
		println(o.readOnlyGetter = 5);
		println(o.hidden = 6);
		println(o.ratio = 1);
		println(o.plain = 2);
		var a = 0, b = 0;
		println(a = b = 4);
		println(a + b);
		println(a += 3);
		println(++a);
		var floats = [0.5];
		println(floats[0] = 2);
		println(floats[0] += 1);
		var map = ["k" => 1];
		println(map["k"] = 5);
		var object:Dynamic = {x: 1};
		println(object.x = 9);
		println(object.x);
		o.inside();
		println(Item.s = 3);
		println(Item.s += 2);
		println(++Item.s);
		println(Item.s++);
		Item.insideStatic();
		var m = new Meters();
		println(m.value = 1);
		println(m.value += 1);
		println(++m.value);
		println(m.value);
		var total = 0;
		for (i in 0...3)
			total += (o.p = i);
		println(total);
		if ((o.p = 1) > 5)
			println("setter result compared");
	}
}
