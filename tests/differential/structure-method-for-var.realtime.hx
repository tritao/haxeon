// A method stands for a `function` field, not for a var field of its function type, which could be rebound. Haxe reports
// "Field next is method but should be var".
class Counter {
	public function new() {}

	public function next():Int
		return 1;
}

class Main {
	static function main() {
		var counter:{next:() -> Int} = new Counter();
		Sys.println(counter.next());
	}
}
