// A plain `(default, default)` variable does not satisfy a `(get, never)` structure field ("Inconsistent access").
class Plain {
	public var x:Int = 1;

	public function new() {}
}

typedef Readable = {
	var x(get, never):Int;
};

class Main {
	static function main() {
		var s:Readable = new Plain();
		Sys.println(s.x);
	}
}
