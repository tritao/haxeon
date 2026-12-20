import compiler.Compiler;

/**
 * A name a module declares outranks the prelude's: its own enum constructor `Any` in a pattern, or its own type `Result` in an
 * annotation, names no `std.Any` or `std.Result`. A module the prelude's name hid before would otherwise depend on a module it
 * never uses, and a store restart would find its stored outline differing from a fresh parse.
 */
class OwnNameOutranksPreludeMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.update("Kinds.hx", "enum Kind { Any; Other; }\n"
			+ "class Result { public final ok:Bool; public function new(ok:Bool) this.ok = ok; }\n"
			+ "class Kinds { public static function same(a:Kind, b:Kind):Result return new Result(switch [a, b] { "
			+ "case [Any, Any], [Other, Other]: true; default: false; }); }");
		compiler.update("Main.hx",
			"class Main { public static function main():Int return Kinds.same(Any, Any).ok ? 1 : 0; }");
		compiler.compile("Main");
		for (prelude in ["std.Any", "std.Result"])
			if (compiler.dependentModules(prelude).indexOf("Kinds") >= 0)
				throw 'Kinds depends on $prelude, which its own declaration of that name hides';
		Sys.println("PASS: a module's own enum constructor and type outrank the prelude's names");
	}
}
