// expect-exit: 42

@:hlNative("std", "sys_exit")
extern function exit(code:Int):Void;

typedef Point2D = {
	var x:Int;
	var y:Int;
}

typedef HasX = {
	var x:Int;
}

class Main {
	static function sumX(items:Array<HasX>):Int {
		var total = 0;
		for (item in items)
			total += item.x;
		return total;
	}

	static function main() {
		// 1. Dynamic holding a closed wider-structure array cast directly to Array<{x:Int}>.
		var wider:Array<Point2D> = [{x: 10, y: 1}, {x: 12, y: 2}];
		var dyn:Dynamic = wider;
		var narrowed:Array<HasX> = dyn;

		var a = narrowed[0].x; // 10
		var b = sumX(narrowed); // 22

		// 2. Array methods (slice, copy) on the structure-array view.
		var sliced = narrowed.slice(1, 2);
		var c = sliced.length == 1 ? sliced[0].x : -100; // 12
		var copied = narrowed.copy();
		var d = copied.length == 2 ? copied[1].x : -100; // 12

		// 3. Dynamic holding Array<Dynamic> of heterogeneous structs cast to Array<HasX>.
		var mixed:Array<Dynamic> = [{x: 5, label: "a"}, {x: 3, flag: true}];
		var dynMixed:Dynamic = mixed;
		var viewMixed:Array<HasX> = dynMixed;
		var e = sumX(viewMixed); // 8

		// Search by identity through the view and remove from the original storage.
		var first = narrowed[0], other:HasX = {x: 10};
		if (narrowed.indexOf(first) != 0 || narrowed.indexOf(other) != -1 || narrowed.remove(other)
			|| !narrowed.remove(first) || wider.length != 1 || wider[0].y != 2) exit(1);

		// Check storage at the cast even when there are no elements to inspect.
		var numbers:Array<Int> = [];
		var erased:Dynamic = numbers;
		var rejected = false;
		try {
			var invalid:Array<HasX> = cast erased;
			if (invalid.length == 0) exit(2);
		} catch (_:Dynamic) {
			rejected = true;
		}
		if (!rejected) exit(3);

		// 10 + 22 + 12 + 12 + 8 - 22 = 42
		exit(a + b + c + d + e - 22);
	}
}
