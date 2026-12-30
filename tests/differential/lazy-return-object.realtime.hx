class Counter {
	var count = 0;

	public function new() {}

	public function step() return ++count;

	public function adder() return (x:Int) -> x + count;

	public function snapshot() return {count: count, label: "counter"};
}

class Main {
	static function pair(a:Int, b:String) return {first: a, second: b};

	static function scale(factor:Float) return (x:Float) -> x * factor;

	static function main() {
		var p = pair(3, "three");
		println(p.first + 1);
		println(p.second.byteLength());
		var triple = scale(3);
		println(triple(1.5));
		var c = new Counter();
		c.step();
		c.step();
		println(c.adder()(10));
		var s = c.snapshot();
		println(s.label + ":" + s.count);
	}
}
