// An abstract class cannot be instantiated directly.
abstract class Shape {
	public function new() {}

	abstract public function area():Int;
}

class Main {
	static function main():Void {
		new Shape();
	}
}
