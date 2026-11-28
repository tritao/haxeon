// A callback whose declared result is `Void` fixes the call's type parameter, as Haxe infers it.
class Main {
	static function keep<T>(run:Void->T):T
		return run();

	static function main() {
		var n = 0;
		keep(function():Void {
			n++;
		});
		var s = keep(function():String return "s" + n);
		Sys.println(s);
	}
}
