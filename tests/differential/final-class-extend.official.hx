// A final class cannot be extended.
final class Sealed {
	public function new() {}
}

class Sub extends Sealed {
	public function new()
		super();
}

class Main {
	static function main():Void {
		new Sub();
	}
}
