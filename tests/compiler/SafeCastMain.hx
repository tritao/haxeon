import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * What `value is Type`, `value as? Type` and `case name is Type:` type, and the errors for the types and forms they reject. Their
 * values at run time are the programs' (`is-narrowing`, `safe-cast`, `switch-type-tests`).
 */
class SafeCastMain {
	static final PRELUDE = [
		"package app;",
		"class Base { public function new() {} }",
		"class Child extends Base { public function new() super(); public function size():Int return 1; }",
		"class Box<T> { public final value:T; public function new(value:T) this.value = value; }",
		"abstract Id(Int) { public function new(value:Int) this = value; }",
		"typedef Shape = {name:String};",
		"enum Slot { Full(value:Any); Free; }",
		""
	].join("\n");

	static function main():Void {
		var accepted = [
			"a comprehension's element type"
				=> "final found:Array<Child> = [for (b in list) if (b is Child) b]; return found.length;",
			"a parenthesized filter's element type"
				=> "final found = [for (b in list) if ((b is Child)) b]; return found[0].size();",
			"a number" => "return v is Int ? v & 1 : 0;",
			"a Float, which an Int converts to"
				=> "if (v is Float) { final f:Float = v; return Math.trunc(f); } return 0;",
			"a guard" => "if (!(v is Int)) return 0; return v + 1;",
			"both operators" => "return v is Int && v > 1 || !(v is Child) || v.size() == 1 ? 1 : 0;",
			"a number tested as a wider one"
				=> "if (v is Int8 && v is Int && v is Float) { final n:Int8 = v; return n; } return 0;",
			"an unsigned number tested as an Int64"
				=> "if (v is UInt32 && v is Int64) { final n:UInt32 = v; return n == 1 ? 1 : 0; } return 0;",
			"a number tested as a narrower one"
				=> "if (v is Float && v is Int) { final n:Int = v; return n; } return 0;",
			"a value that is one already" => "final c = new Child(); return c is Base ? c.size() : 0;",
			"a closure of a final local"
				=> "final k = v; if (k is Child) { final f = () -> k.size(); return f(); } return 0;",
			"a cast with a fallback" => "return v as? Int ?? 3;",
			"a cast that is checked" => "final c = v as? Child; return c == null ? 0 : c.size();",
			"a type pattern"
				=> "return switch v { case c is Child: c.size(); case n is Int if (n > 1): n; case _: 0; };",
			"a type pattern on a statement" => "switch v { case c is Child: return c.size(); } return 0;",
			"a wildcard type pattern in match" => "return slot.match(Full(_ is Int)) ? 1 : 0;",
			"locals named as the words" => "final as = 1, is = 2; return as > 0 ? as : is;"
		];
		for (description => body in accepted) {
			var found = check(body);
			if (found.length > 0)
				throw 'Expected $description to type, got $found';
		}

		var arguments = "are erased at run time: write",
			rejected = [
				"return (v as? Id) == null ? 0 : 1;" => 'E1016 "app.Id" is an abstract, which has no runtime type',
				"return (v as? Shape) == null ? 0 : 1;"
					=> 'E1016 "app.Shape" is a structure type, which has no runtime type',
				"return (v as? Nope) == null ? 0 : 1;" => 'E1007 Unknown type "Nope"',
				"return (v as? Box<Int>) == null ? 0 : 1;" => 'type arguments of "Box", which $arguments "Box" alone',
				"return (v as? Array<Int>) == null ? 0 : 1;"
					=> 'type arguments of "Array", which $arguments "Array" alone',
				"return v is Box<Int> ? 0 : 1;" => 'type arguments of "Box", which $arguments "Box" alone',
				"return switch v { case x is Id: 1; case _: 0; };"
					=> 'E1016 "app.Id" is an abstract, which has no runtime type',
				"return switch v { case x is Int: x; };" => "E1021 Switch is missing cases",
				"return switch v { case X is Int: 1; case _: 0; };"
					=> "E1019 A type test in a case binds a lower-case name or `_`",
				"return switch v { case x = y is Int: 1; case _: 0; };" => 'E1019 The type test binds "y" already',
				"return switch [v, v] { case x is Int: 1; case _: 0; };"
					=> "E1019 An extractor or type test cannot read a whole tuple",
				"return slot.match(Full(x is Int)) ? 1 : 0;"
					=> "E1019 Pattern variables are not allowed in .match patterns",
				"final c:Child = v as? Child; return c.size();"
					=> "E1005 Null safety: Cannot assign nullable value here."
			];
		for (body => message in rejected) {
			var found = check(body);
			if (found.length != 1 || found[0].indexOf(message) < 0)
				throw 'Expected "$message" for `$body`, got $found';
		}
		Sys.println("PASS: type tests narrow, and safe casts and type patterns type and report what they cannot test");
	}

	/** The errors of building `body`. */
	static function check(body:String):Array<String> {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({});
		compiler.update("app/Main.hx",
			PRELUDE
			+ 'function check(v:Any, slot:Slot, list:Array<Base>):Int { $body }\nfunction main():Void check(1, Free, []);\n');
		try {
			compiler.compile("app.Main");
			return [];
		} catch (error:CompileError)
			return [for (each in error.diagnostics) each.code + " " + each.message];
	}
}
