// Calling a private constructor from outside its declaring class is a compile error.
class Secret {
	function new() {}
}

class Main {
	static function main():Void {
		new Secret();
	}
}
