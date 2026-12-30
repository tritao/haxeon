// Stores of new values into blocks that a collection already found live, one kind of store per line, for the card
// barrier's checker and young collections (tests/integration/test-gc-cards.sh, test-gc-young.sh): each store must go
// through the write barrier, or the checker reports the word at the next collection. Run alone, it only checks the
// values it stored. The test also drops each family of barriers in turn, and the checker must see each.
import runtime.DynamicAccess;
import std.collections.MapWalkRecord;
import std.thread.ThreadLocal;

enum Shape {
	Leaf;
	Pair(left:Shape, right:Shape);
	Named(name:String, value:Dynamic);
}

class Box {
	public var value:Dynamic;
	public var items:Array<Box>;
	public var names:Map<String, Box>;
	public var numbers:Map<Int, Box>;
	public var objects:Map<Box, Box>;
	public var shape:Shape;
	public var callback:Void->Int;
	public var label:String;
	public var nested:Null<Box>;

	public function new() {
		items = [];
		names = new Map();
		numbers = new Map();
		objects = new Map();
		shape = Leaf;
		callback = () -> 0;
		label = "";
	}

	public function count():Int {
		return items.length;
	}
}

// A structure value held inline in an array: its fields are stored by address.
struct Slot {
	public var box:Box;
	public var number:Int;

	public function new(box:Box, number:Int) {
		this.box = box;
		this.number = number;
	}
}

class Main {
	static var kept:Array<Box> = [];
	static var keys:Array<Box> = [];
	static var slots:Array<Slot> = [];
	// Set through natives: Reflect.setField on anonymous objects, and a thread-local's value.
	static var dynamics:Array<Dynamic> = [];
	static var local = new ThreadLocal<Box>();
	// Grown past a megabyte, so its storage is a large block, alone on its page.
	static var large:Array<Box> = [];

	// Sizing collections by the live data makes a full collection count the free memory of every page, large ones too.
	@:hlNative("std", "gc_set_live_ratio") static function setLiveRatio(ratio:Float):Void {}

	static function fresh(i:Int):Box {
		var box = new Box();
		box.label = "fresh " + i;
		return box;
	}

	static function store(round:Int):Void {
		for (i in 0...kept.length) {
			var old = kept[i];
			var n = round * 1000 + i;
			old.value = fresh(n);
			old.nested = fresh(n + 1);
			old.label = "label " + n;
			old.items[i % old.items.length] = fresh(n + 2);
			old.items.push(fresh(n + 3));
			old.names.set("k" + (i % 7), fresh(n + 4));
			old.numbers.set(i % 5, fresh(n + 5));
			old.objects.set(keys[i % keys.length], fresh(n + 6));
			old.shape = Pair(Named("n" + n, fresh(n + 7)), Leaf);
			var captured = fresh(n + 8);
			old.callback = () -> captured.label.byteLength();
			var copy = old.items.copy();
			old.items = copy.concat([fresh(n + 9)]);
			old.items.insert(0, fresh(n + 10));
			old.items.reverse();
			old.items.sort((a, b) -> a.label < b.label ? -1 : (a.label > b.label ? 1 : 0));
			var dynamicValue:Dynamic = old;
			dynamicValue.value = fresh(n + 11);
			var anon = {inner: fresh(n + 12), count: n};
			old.value = anon;
			anon.inner = fresh(n + 13);
			slots[i].box = fresh(n + 14);
			slots[(i + 1) % slots.length] = new Slot(fresh(n + 15), n);
			DynamicAccess.setField(dynamics[i], "value", fresh(n + 16));
			DynamicAccess.setField(dynamics[i], "round" + round, fresh(n + 17));
		}
		local.value = fresh(round * 1000 + 999);
		for (i in 0...64)
			large[i * 2000] = fresh(round * 1000 + i);
	}

	static function check(round:Int):Int {
		var total = 0;
		for (i in 0...kept.length) {
			var old = kept[i];
			var n = round * 1000 + i;
			var nested = old.nested;
			if (nested == null || nested.label != "fresh " + (n + 1)) throw "nested " + i;
			if (old.names.get("k" + (i % 7)) == null) throw "names " + i;
			if (old.numbers.get(i % 5) == null) throw "numbers " + i;
			if (old.objects.get(keys[i % keys.length]) == null) throw "objects " + i;
			switch (old.shape) {
				case Pair(Named(_, value), _):
					if ((value:Box).label != "fresh " + (n + 7)) throw "shape " + i;
				default:
					throw "shape kind " + i;
			}
			if (old.callback() != ("fresh " + (n + 8)).byteLength()) throw "callback " + i;
			if (old.value.inner.label != "fresh " + (n + 13)) throw "anon " + i;
			// slot i took a box at step i, then slot 0 a whole value at the last step
			var expected = i == 0 ? round * 1000 + slots.length - 1 + 15 : n + 14;
			if (slots[i].box.label != "fresh " + expected) throw "slot " + i;
			if ((DynamicAccess.field(dynamics[i], "value"):Box).label != "fresh " + (n + 16)) throw "dynamic " + i;
			if ((DynamicAccess.field(dynamics[i], "round" + round):Box).label != "fresh " + (n + 17))
				throw "added " + i;
			total += old.count();
		}
		var held = local.value;
		if (held == null || held.label != "fresh " + (round * 1000 + 999)) throw "local";
		for (i in 0...64)
			if (large[i * 2000].label != "fresh " + (round * 1000 + i)) throw "large " + i;
		return total;
	}

	static function main():Void {
		setLiveRatio(2.0);
		var shared = fresh(-1);
		for (i in 0...140000)
			large.push(shared);
		for (i in 0...64) {
			var box = new Box();
			box.items = [for (j in 0...4) fresh(j)];
			kept.push(box);
			keys.push(fresh(-i));
			slots.push(new Slot(fresh(i), i));
			dynamics.push({seed: i});
		}
		// HashMap keeps entries in arrays. Its native walk records still link old records to
		// fresh successors in std/maps when a map is cleared during iteration.
		var walks = [for (_ in 0...256) MapWalkRecord.create()];
		std.memory.Collector.collectFully();
		for (walk in walks)
			walk.cleared();
		std.memory.Collector.collectFully();
		for (walk in walks)
			if (walk.successor() == null) throw "map walk lost its successor";
		var total = 0;
		for (round in 0...6) {
			// What is kept is old after this collection, and everything store() makes is young.
			std.memory.Collector.collectFully();
			store(round);
			// Churn, so collections also land between the stores of the next round.
			var churn = 0;
			for (k in 0...2000)
				churn += fresh(k).label.byteLength();
			total += check(round) + churn % 2;
		}
		println("stores checked " + total);
	}
}
