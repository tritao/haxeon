// Marking a method override when no base class declares it is a compile error.
class Base {
	public function new() {}
}

class Sub extends Base {
	public function new()
		super();

	override public function ghost():Int
		return 1;
}

class Main {
	static function main():Void {
		new Sub().ghost();
	}
}
