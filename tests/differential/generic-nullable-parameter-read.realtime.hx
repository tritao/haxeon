// A `Null<T>` is read as a `T`, as Haxe unifies them: a generic function and a generic class return what `Array.shift` and
// `Array.pop` give, and a missing value reads as `T`'s null.
class Queue<T> {
	final values:Array<T>;

	public function new(values:Array<T>)
		this.values = values;

	public function next():T
		return values.shift();
}

class Main {
	static function first<T>(values:Array<T>):T
		return values.shift();

	static function last<T>(values:Array<T>):T {
		var value:Null<T> = values.pop();
		return value;
	}

	static function main() {
		println(first([3, 4]));
		println(first(["a", "b"]));
		println(last([5, 6]));
		var queue = new Queue(["x", "y"]);
		println(queue.next());
		println(queue.next());
		println(queue.next());
		println(first(([]:Array<String>)));
	}
}
