// Overriding a final method declared on the base class is a compile error.
class Base {
	public function new() {}

	public final function id():Int return 1;
}

class Sub extends Base {
	public function new()
		super();

	override public function id():Int
		return 2;
}

class Main {
	static function main():Void {
		new Sub().id();
	}
}
