// Custom Iterator<T> and Iterable<T>: direct loops, nested fresh iteration, break/continue, comprehensions and generic helpers.
class StepIterator {
	var current:Int;
	final limit:Int;
	final step:Int;

	public function new(start:Int, limit:Int, step:Int) {
		this.current = start;
		this.limit = limit;
		this.step = step;
	}

	public function hasNext():Bool
		return current < limit;

	public function next():Int {
		var value = current;
		current += step;
		return value;
	}
}

class StepRange {
	final start:Int;
	final limit:Int;
	final step:Int;

	public function new(start:Int, limit:Int, step:Int) {
		this.start = start;
		this.limit = limit;
		this.step = step;
	}

	public function iterator():Iterator<Int>
		return new StepIterator(start, limit, step);
}

class Main {
	static function collect<T>(source:Iterable<T>):Array<T>
		return [for (item in source) item];

	static function countMatching<T>(source:Iterable<T>, test:T->Bool):Int {
		var total = 0;
		for (item in source)
			if (test(item))
				total++;
		return total;
	}

	static function main():Void {
		var range = new StepRange(1, 10, 2);
		var direct:Array<Int> = [];
		for (v in range) {
			if (v == 5)
				continue;
			if (v == 9)
				break;
			direct.push(v);
		}
		Sys.println(direct.join(","));

		// Nested iteration over the same Iterable creates independent iterators.
		var pairs:Array<String> = [];
		var small = new StepRange(1, 4, 1);
		for (a in small)
			for (b in small)
				if (a <= b)
					pairs.push(a + ":" + b);
		Sys.println(pairs.join(" "));

		// Direct Iterator<T> loop and empty Iterable.
		var iter:Iterator<Int> = range.iterator();
		var pulled = [for (x in iter) x * 2];
		Sys.println(pulled.join(","));

		var empty = new StepRange(5, 5, 1);
		Sys.println(collect(empty).length);

		// Generic Iterable<T> accepts both custom iterables and Array<T>.
		Sys.println(collect(range).join(","));
		Sys.println(collect(["x", "y", "z"]).join(","));
		Sys.println(countMatching(range, x -> x > 3) + " " + countMatching([10, 20, 30], x -> x >= 20));
	}
}
