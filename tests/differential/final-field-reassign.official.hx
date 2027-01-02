// A final instance field cannot be reassigned after initialization.
class Box {
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

class Main {
	static function main():Void {
		var box = new Box(1);
		box.value = 2;
	}
}
