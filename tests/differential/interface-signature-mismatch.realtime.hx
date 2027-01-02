// Implementing an interface method with an incompatible signature is a compile error.
interface Reader {
	function read(offset:Int):String;
}

class BadReader implements Reader {
	public function new() {}

	public function read(offset:Int):Int
		return offset;
}

class Main {
	static function main():Void {
		var r:Reader = new BadReader();
		r.read(0);
	}
}
