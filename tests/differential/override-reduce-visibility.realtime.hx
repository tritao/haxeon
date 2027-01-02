// Overriding a public base class method with private visibility is a compile error.
class Base {
	public function new() {}

	public function show():Int
		return 1;
}

class Sub extends Base {
	public function new()
		super();

	override private function show():Int
		return 2;
}

class Main {
	static function main():Void {
		new Sub();
	}
}
