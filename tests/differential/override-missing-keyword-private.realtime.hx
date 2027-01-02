// Redeclaring an inherited private instance method without 'override' is a compile error.
class Base {
	public function new() {}

	function helper():Int
		return 1;
}

class Sub extends Base {
	public function new()
		super();

	function helper():Int
		return 2;
}

class Main {
	static function main():Void {
		new Sub();
	}
}
