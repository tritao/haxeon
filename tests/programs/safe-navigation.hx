// Safe navigation (`?.`): member reads, method calls, chaining, short-circuiting, `??` pairing, calls to Void methods,
// and `@:nullSafety(Strict)`.

@:nullSafety(Strict)
class Node {
	public final value:Int;
	public final next:Null<Node>;

	public function new(value:Int, ?next:Node) {
		this.value = value;
		this.next = next;
	}

	public function add(delta:Int):Int
		return value + delta;

	public function pick<T>(x:T):T
		return x;

	public function touch():Void
		SafeNavChecks.calls++;
}

@:nullSafety(Strict)
class SafeNavChecks {
	public static var calls = 0;

	static function fetch(node:Null<Node>):Null<Node> {
		calls++;
		return node;
	}

	static function boom():Int {
		calls += 100;
		return 1;
	}

	public static function run():Int {
		var leaf = new Node(10);
		var head = new Node(5, leaf);
		var missing:Null<Node> = null;

		// Member access + chaining.
		var v1:Null<Int> = head?.next?.value;
		var v2:Null<Int> = leaf?.next?.value;
		var v3:Null<Int> = missing?.value;
		if (v1 != 10 || v2 != null || v3 != null)
			return 1;

		// Paired with `??`.
		if ((head?.next?.value ?? 0) != 10 || (missing?.next?.value ?? 99) != 99)
			return 2;

		// Receiver evaluated exactly once; arguments short-circuit on null.
		calls = 0;
		var sum = fetch(head)?.add(3);
		if (sum != 8 || calls != 1)
			return 3;
		var skipped = fetch(missing)?.add(boom());
		if (skipped != null || calls != 2)
			return 4;

		// Generic method call via `?.`.
		var picked:Null<Int> = head?.pick<Int>(42);
		var noPick:Null<Int> = missing?.pick<Int>(42);
		if (picked != 42 || noPick != null)
			return 5;

		// Ordinary ternary still parses normally.
		var flag = true;
		var half = flag ? 0.5 : 1.0;
		if (half != 0.5)
			return 6;

		// A call to a Void method, as a statement and as the body of a function returning Void.
		calls = 0;
		head?.touch();
		missing?.touch();
		var later:Void->Void = () -> head?.touch();
		var laterMissing:Void->Void = () -> missing?.touch();
		later();
		laterMissing();
		if (calls != 2)
			return 7;

		return 42;
	}
}

function main():Int
	return SafeNavChecks.run();
