// Redeclaring an inherited non-abstract instance method without 'override' is a compile error.
class Base {
	public function new() {}

	public function greet():String
		return "hello";
}

class Sub extends Base {
	public function new()
		super();

	public function greet():String
		return "hi";
}

class Main {
	static function main():Void {
		new Sub().greet();
	}
}
