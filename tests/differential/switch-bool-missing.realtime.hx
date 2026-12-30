// A switch over Bool without a default covers `true` and `false`, as a statement too.
import runtime.SystemRandom;

class Main {
	static function main() {
		var b = SystemRandom.next(2) == 0;
		switch (b) {
			case true:
				println("yes");
		}
	}
}
