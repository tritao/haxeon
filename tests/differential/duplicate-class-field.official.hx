// Declaring two fields with the same name in one class is a compile error.
class Dup {
	public var value:Int = 1;
	public var value:Int = 2;

	public function new() {}
}

class Main {
	static function main():Void {
		new Dup();
	}
}
