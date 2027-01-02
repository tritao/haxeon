// Passing a type that does not satisfy a generic constraint is a compile error.
interface Measurable {
	function size():Int;
}

class Plain {
	public function new() {}
}

class Main {
	static function measure<T:Measurable>(item:T):Int
		return item.size();

	static function main():Void {
		measure(new Plain());
	}
}
