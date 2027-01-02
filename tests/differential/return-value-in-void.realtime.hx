// Returning a value from a Void function is a compile error.
class Main {
	static function work():Void {
		return 1;
	}

	static function main():Void {
		work();
	}
}
