// An overriding method must have compatible parameter types with its base class method.
class Base {
	public function new() {}

	public function accept(value:Int):Int
		return value;
}

class Sub extends Base {
	public function new()
		super();

	override public function accept(value:String):Int
		return value.length;
}

class Main {
	static function main():Void {
		new Sub().accept("x");
	}
}
