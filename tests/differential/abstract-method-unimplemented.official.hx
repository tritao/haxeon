// A concrete subclass must implement every abstract method inherited from its abstract base class.
abstract class Shape {
	public function new() {}

	abstract public function area():Int;
}

class Incomplete extends Shape {
	public function new()
		super();
}

class Main {
	static function main():Void {
		new Incomplete();
	}
}
