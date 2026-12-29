import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * Strict null safety across a closure that may run later: what flow proved of a captured `final` local, or of a parameter, loop
 * variable or pattern binding nothing writes, holds in the closure, as its environment holds the value. A `var` may be written
 * after the closure is made, so nothing proved of one holds, and neither does what a branch proved for a closure made outside it.
 */
class FinalClosureNarrowingMain {
	static final PRELUDE = [
		"package app;",
		"enum Event { Named(name:Null<String>); }",
		"function use(text:String):Int return text.byteLength();",
		"function run(escaping callback:() -> Int):Int return callback();",
		""
	].join("\n");

	static final NULLABLE =
		"Null safety: Cannot pass nullable value to not-nullable argument \"text\" of function \"use\".";

	static function main():Void {
		var kept = [
			"an arrow passed on" => "final s = m; if (s == null) return 0; return run(() -> use(s));",
			"a stored arrow" => "final s = m; if (s == null) return 0; var f = () -> use(s); return f();",
			"an anonymous function"
				=> "final s = m; if (s == null) return 0; var f = function() { return use(s); }; return f();",
			"a named local function"
				=> "final s = m; if (s == null) return 0; function f():Int return use(s); return f();",
			"nested closures"
				=> "final s = m; if (s == null) return 0; var f = () -> { var g = () -> { var h = () -> use(s); return h(); }; return g(); }; return f();",
			"a member of the value"
				=> "final s = m; if (s == null) return 0; var f = () -> s.byteLength(); return f();",
			"a closure made in the branch" => "final s = m; if (s != null) return run(() -> use(s)); return 0;",
			"a guard joined by &&" => "final s = m; return s != null && run(() -> use(s)) > 0 ? 1 : 0;",
			"a parameter" => "if (m == null) return 0; return run(() -> use(m));",
			"a parameter of a closure"
				=> "var f = (s:Null<String>) -> { if (s == null) return 0; return run(() -> use(s)); }; return f(m);",
			"a loop variable" => "var n = 0; for (s in [m]) if (s != null) n += run(() -> use(s)); return n;",
			"a key-value loop variable"
				=> "var n = 0; for (i => s in [m]) if (s != null) n += run(() -> use(s) + i); return n;",
			"a pattern binding"
				=> "return switch Named(m) { case Named(s): if (s == null) 0 else run(() -> use(s)); };",
			"a final of a final" => "final s = m; if (s == null) return 0; final t = s; return run(() -> use(t));"
		];
		for (description => body in kept) {
			var found = analyse(body);
			if (found.length > 0)
				throw 'What is proved of $description must hold in its closure, got $found';
		}

		var forgotten = [
			"a var written after the closure is made"
				=> 'var s:Null<String> = "a"; if (s != null) { var f = () -> use(s); s = null; return f(); } return 0;',
			"a var nothing writes" => "var s = m; if (s == null) return 0; var f = () -> use(s); return f();",
			"a var declared without a value"
				=> "var s:Null<String>; s = m; if (s == null) return 0; return run(() -> use(s));",
			"a var captured through a closure"
				=> "var s = m; if (s == null) return 0; var f = () -> { var g = () -> use(s); return g(); }; return f();",
			"a parameter written after the closure is made"
				=> "if (m == null) return 0; var f = () -> use(m); m = null; return f();",
			"a parameter another closure writes"
				=> "if (m == null) return 0; var clear = () -> { m = null; }; var f = () -> use(m); clear(); return f();",
			"a loop variable the body writes"
				=> "var n = 0; for (s in [m]) if (s != null) { var f = () -> use(s); s = null; n += f(); } return n;",
			"a final outside the branch that proves it"
				=> "final s = m; if (s != null) use(s); var f = () -> use(s); return f();",
			"a final before the check" => "final s = m; var f = () -> use(s); if (s == null) return 0; return f();",
			"a final in the branch that proves it null"
				=> "final s = m; if (s == null) return run(() -> use(s)); return 0;",
			"a var in a closure, of a final outside it"
				=> "final s = m; if (s == null) return 0; var f = () -> { var t:Null<String> = s; if (t == null) return 0; var g = () -> use(t); t = null; return g(); }; return f();"
		];
		for (description => body in forgotten) {
			var found = analyse(body);
			if (found.length != 1 || found[0] != "E1005 " + NULLABLE)
				throw 'Nothing may be proved in the closure of $description, got $found';
		}
		followsEdits();
		Sys.println("PASS: strict null safety keeps what is proved of a final local in its closures");
	}

	/** Changing only `final` to `var`, or back, in a function already typed checks it again. */
	static function followsEdits():Void {
		var compiler = session(), body = " s = m; if (s == null) return 0; return run(() -> use(s));";
		for (keyword in ["final", "var", "final"]) {
			var found = check(compiler, keyword + body);
			if ((found.length == 0) != (keyword == "final"))
				throw 'After an edit to $keyword the session reports $found';
		}
	}

	static function session():Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({});
		return compiler;
	}

	static function analyse(body:String):Array<String>
		return check(session(), body);

	/** The errors of building `body` in `compiler`. */
	static function check(compiler:Compiler, body:String):Array<String> {
		compiler.update("app/Main.hx",
			PRELUDE + 'function check(m:Null<String>):Int { $body }\nfunction main():Void check(null);\n');
		try {
			compiler.compile("app.Main");
			return [];
		} catch (error:CompileError)
			return [for (each in error.diagnostics) each.code + " " + each.message];
	}
}
