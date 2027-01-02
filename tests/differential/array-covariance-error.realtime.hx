// Array<T> is invariant: Array<Derived> cannot be assigned where Array<Base> is expected.
class Base {
	public function new() {}
}

class Derived extends Base {
	public function new()
		super();
}

class Main {
	static function main():Void {
		var derived:Array<Derived> = [new Derived()];
		var bases:Array<Base> = derived;
		bases.push(new Base());
	}
}
