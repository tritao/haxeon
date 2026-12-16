// An interface value stands for a structure through its variables and methods, as the same object: writes through the
// structure are seen through the interface and the class (docs/design/STRUCTURE_VALUES.md, slice 4).
interface Countable {
	var count:Int;
	function next():Int;
}

typedef Counter = {
	var count:Int;
	function next():Int;
};

class Clicks implements Countable {
	public var count:Int = 0;

	public function new() {}

	public function next():Int
		return ++count;
}

class Main {
	static function main() {
		var clicks = new Clicks();
		var countable:Countable = clicks;
		var counter:Counter = countable;
		counter.next();
		counter.count += 10;
		Sys.println(clicks.count + " " + countable.next() + " " + counter.count);
		Sys.println(counter == countable);
	}
}
