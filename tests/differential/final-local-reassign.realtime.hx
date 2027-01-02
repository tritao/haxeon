// A final local variable cannot be reassigned.
class Main {
	static function main():Void {
		final count = 1;
		count = 2;
	}
}
