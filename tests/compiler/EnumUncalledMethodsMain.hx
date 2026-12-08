import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;

/**
 * Every method of an enum is typed once with the enum's type parameters as themselves, whether or not anything calls it: an
 * error in a method nothing calls is reported, and so is one that an instance hides (a `T` used as a `String`, which an
 * `Opt<String>` would accept), once also when something calls it. The code of each call is still typed for its instance.
 */
class EnumUncalledMethodsMain {
	static function main():Void {
		expectErrors("an uncalled method",
			"enum E { A; B; public function f():String return 1; }", "",
			['Type mismatch for return: expected String, got Int']);
		expectErrors("an uncalled static method",
			"enum E { A; public static function make():E return missing; }", "", ['Unknown variable "missing"']);
		expectErrors("a generic enum's method",
			"enum Opt<T> { Some(value:T); None; public function text():String"
			+ " return switch this { case Some(v): v; case None: \"\"; } }", "",
			['Type mismatch for switch branch: expected String, got T']);
		expectErrors("a generic enum's method called at an instance that hides the error",
			"enum Opt<T> { Some(value:T); None; public function text():String"
			+ " return switch this { case Some(v): v; case None: \"\"; } }",
			'var o:Opt<String> = Some("x"); o.text();', ['Type mismatch for switch branch: expected String, got T']);
		expectErrors("a method's own type parameter",
			"enum Opt<T> { Some(value:T); None; public function map<U>(f:T->U):Opt<U>"
			+ " return switch this { case Some(v): Some(v); case None: None; } }", "",
			['Type mismatch for argument 1 to "Some": expected U, got T']);
		Frontend.compile("enum Opt<T> { Some(value:T); None; public function get(fallback:T):T"
			+ " return switch this { case Some(v): v; case None: fallback; }"
			+ " public function map<U>(f:T->U):Opt<U> return switch this { case Some(v): Some(f(v)); case None: None; }"
			+ " public static function of<V>(value:V):Opt<V> return Some(value); }"
			+ " function main():Int return Opt.of(1).map(v -> v + 1).get(0) - 2;");
		Sys.println("PASS: an enum's methods are typed with its type parameters as themselves, whether or not anything calls them");
	}

	static function expectErrors(label:String, declarations:String, body:String, messages:Array<String>):Void {
		try {
			Frontend.compile(declarations + ' function main():Int { $body return 0; }');
		} catch (error:CompileError) {
			var got = [for (diagnostic in error.diagnostics) diagnostic.message];
			if (got.join("\n") != messages.join("\n"))
				throw '$label: expected ${messages.join(" | ")}, got ${error.formatAll()}';
			return;
		}
		throw '$label: the source was expected not to compile';
	}
}
