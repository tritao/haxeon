// Overriding a final method inherited across multiple base classes is a compile error.
class Base {
	public function new() {}

	public final function id():Int return 1;
}

class Mid extends Base {
	public function new()
		super();
}

class Leaf extends Mid {
	public function new()
		super();

	override public function id():Int
		return 2;
}

class Main {
	static function main():Void {
		new Leaf().id();
	}
}
