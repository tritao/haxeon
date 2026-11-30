// A value of a type parameter bound to a new local is that local's own copy when the parameter stands for a struct, as a
// struct bound to a local is: changing the original afterwards leaves what the local holds as it was.

struct Point {
	public var x:Int;

	public function new(x:Int) {
		this.x = x;
	}
}

/** The first value, held in a local while `change` runs. */
function holdFirst<T>(values:Array<T>, change:Void->Void):T {
	var held = values[0];
	change();
	return held;
}

/** The value of a nullable local, held while `change` runs. */
function holdOptional<T>(values:Array<T>, change:Void->Void):Null<T> {
	var held:Null<T> = values.length > 0 ? values[0] : null;
	change();
	return held;
}

class Box<T> {
	public var value:T;

	public function new(value:T) {
		this.value = value;
	}

	/** The boxed value, held in a local while `change` runs. */
	public function hold(change:Void->Void):T {
		var held = value;
		change();
		return held;
	}
}

function main():Int {
	var points = [new Point(1)];
	if (holdFirst(points, () -> points[0].x = 5).x != 1 || points[0].x != 5)
		return 1;
	var held = holdOptional(points, () -> points[0].x = 7);
	if (held == null || held.x != 5)
		return 2;
	var box = new Box(new Point(3));
	if (box.hold(() -> box.value.x = 9).x != 3 || box.value.x != 9)
		return 3;
	if (holdFirst([10, 20], () -> {}) != 10)
		return 4;
	return 42;
}
