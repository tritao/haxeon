// `break` outside a loop (including inside a closure created within a loop) is a compile error.
class Main {
	static function main():Void {
		for (i in 0...3) {
			var stop = () -> {
				break;
			};
			stop();
		}
	}
}
