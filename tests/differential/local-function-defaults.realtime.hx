// Every kind of function fills its own defaults: a local function, a lambda and an arrow function given null for an
// argument with a default replace it, as methods do, through a direct call and through a typed function value.
import std.process.Environment;

class Main {
	static function main() {
		function loc(x:Int = 4, ?y:String = "y", ?z:Array<Int>) return x + y + z;
		println(loc());
		println(loc(1, null));
		println(loc(2, "q", [1]));
		var lam = function(?s:String = "s", n:Null<Int> = 9) return s + n;
		println(lam());
		println(lam(null, null));
		println(lam("a", 1));
		var typed:(?s:String, ?n:Null<Int>) -> String = lam;
		println(typed(null, null));
		var arrow = (?a:String = "arrow") -> a;
		println(arrow(null));
		var captured = "c";
		var withCapture = function(?t:String = "t") return captured + t;
		println(withCapture(null));
		Environment.exit(0);
	}
}
// @lint:off function-lambda: this test is about the function form
