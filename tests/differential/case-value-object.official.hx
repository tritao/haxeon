// A tuple element's case value is a constant too: a new object compared by reference is rejected, as in Haxe.
class Ref {
	public function new() {}
}

class Main {
	static function main() {
		var r = new Ref();
		Sys.println(switch [r, 1] {
			case [new Ref(), _]: 1;
			case _: 0;
		});
	}
}
