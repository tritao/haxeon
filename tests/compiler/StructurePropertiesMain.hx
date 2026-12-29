using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Frontend;
import compiler.core.Diagnostic.CompileError;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;

/**
 * Accessor (`get`, `set`, `dynamic`, `never`, `null`) fields in structures:
 * - syntax rejections (`final x(get, never)`, `set` on read side, `get` on write side);
 * - illegal read/write/compound/increment access diagnostics matching Haxe 4.3.7;
 * - assignability & variance rejections (plain var -> getter, getter -> setter, invariant `(get, set)`, private class
 *   property, direct object literal against accessor field, `with` update on accessor/unreadable structure);
 * - strict null safety (no spurious W1009 `dynamic-non-null` warning; getter fields are not treated as stable finals);
 * - `--reverse-typing-order` byte-identical output;
 * - warm rebuilds with `--check-reuse` byte-identical to fresh builds;
 * - formatter preservation of accessor structure typedefs.
 */
class StructurePropertiesMain {
	static function main():Void {
		// Syntax rejections
		expectError("final with accessors", "typedef S = { final x(get, never):Int; };",
			'Final structure field "x" cannot declare property accessors');
		expectError("set on read side", "typedef S = { var x(set, never):Int; };",
			'Invalid read access mode "set" on structure field "x"');
		expectError("get on write side", "typedef S = { var x(default, get):Int; };",
			'Invalid write access mode "get" on structure field "x"');

		// Illegal reads and writes
		var decls = "typedef W = { var x(never, set):Int; var y(null, set):Int; var r(get, never):Int; "
			+ "var rn(get, null):Int; var dn(default, null):Int; var dv(default, never):Int; "
			+ "var nn(null, null):Int; var vv(never, never):Int; }; ";
		expectUseError("read (never, set)", decls, "var w:W = cast null; var v:Int = w.x;",
			"This expression cannot be accessed for reading", "x;");
		expectUseError("read (null, set)", decls, "var w:W = cast null; var v:Int = w.y;",
			"This expression cannot be accessed for reading", "y;");
		expectUseError("read (null, null)", decls, "var w:W = cast null; var v:Int = w.nn;",
			"This expression cannot be accessed for reading", "nn;");
		expectUseError("read (never, never)", decls, "var w:W = cast null; var v:Int = w.vv;",
			"This expression cannot be accessed for reading", "vv;");
		expectUseError("write (get, never)", decls, "var w:W = cast null; w.r = 1;",
			"This expression cannot be accessed for writing", "r = 1");
		expectUseError("write (get, null)", decls, "var w:W = cast null; w.rn = 1;",
			"This expression cannot be accessed for writing", "rn = 1");
		expectUseError("write (default, null)", decls, "var w:W = cast null; w.dn = 1;",
			"This expression cannot be accessed for writing", "dn = 1");
		expectUseError("write (default, never)", decls, "var w:W = cast null; w.dv = 1;",
			"This expression cannot be accessed for writing", "dv = 1");
		expectUseError("write (null, null)", decls, "var w:W = cast null; w.nn = 1;",
			"This expression cannot be accessed for writing", "nn = 1");
		expectUseError("write (never, never)", decls, "var w:W = cast null; w.vv = 1;",
			"This expression cannot be accessed for writing", "vv = 1");
		expectUseError("+= on (never, set)", decls, "var w:W = cast null; w.x += 1;",
			"This expression cannot be accessed for reading", "x += 1");
		expectUseError("+= on (get, never)", decls, "var w:W = cast null; w.r += 1;",
			"This expression cannot be accessed for writing", "r += 1");
		expectUseError("++ on (get, never)", decls, "var w:W = cast null; w.r++;",
			"This expression cannot be accessed for writing", "r++");
		expectErrorContains("++ on String (get, set)",
			"typedef S = { var s(get, set):String; }; function f(v:S):Void { v.s++; }",
			"Postfix increment requires a numeric target");

		// Object literals cannot satisfy accessor fields
		expectErrorContains("literal against (get, never)",
			"typedef S = { var x(get, never):Int; }; function main():Int { var s:S = { x: 1 }; return s.x; }",
			"Inconsistent access for field \"x\"");
		expectErrorContains("literal against (get, set)",
			"typedef S = { var x(get, set):Int; }; function main():Int { var s:S = { x: 1 }; return s.x; }",
			"Inconsistent access for field \"x\"");
		expectErrorContains("literal against (default, set)",
			"typedef S = { var x(default, set):Int; }; function main():Int { var s:S = { x: 1 }; return s.x; }",
			"Inconsistent access for field \"x\"");

		// Assignability & variance rejections
		expectErrorContains("plain var to (get, never)",
			"class C { public var x:Int = 1; public function new() {} } "
			+ "typedef S = { var x(get, never):Int; }; "
			+ "function main():Int { var s:S = new C(); return s.x; }",
			"inconsistent access for field x");
		expectErrorContains("(get, never) to (get, set)",
			"typedef A = { var x(get, never):Int; }; typedef B = { var x(get, set):Int; }; "
			+ "function f(a:A):B return a;",
			"inconsistent access for field x");
		expectErrorContains("(get, default) to (get, set)",
			"typedef A = { var x(get, default):Int; }; typedef B = { var x(get, set):Int; }; "
			+ "function f(a:A):B return a;",
			"inconsistent access for field x");
		expectErrorContains("(default, set) to (get, set)",
			"typedef A = { var x(default, set):Int; }; typedef B = { var x(get, set):Int; }; "
			+ "function f(a:A):B return a;",
			"inconsistent access for field x");
		expectErrorContains("(get, set) invariant Sub -> Base",
			"class Base { public function new() {} } class Sub extends Base { public function new() super(); } "
			+ "typedef A = { var x(get, set):Sub; }; typedef B = { var x(get, set):Base; }; "
			+ "function f(a:A):B return a;",
			"field x:");
		expectErrorContains("(never, set) contravariant rejects Sub -> Base",
			"class Base { public function new() {} } class Sub extends Base { public function new() super(); } "
			+ "typedef A = { var x(never, set):Sub; }; typedef B = { var x(never, set):Base; }; "
			+ "function f(a:A):B return a;",
			"field x:");
		expectErrorContains("private class (get, never) property",
			"class C { var x(get, never):Int; function get_x():Int return 1; public function new() {} } "
			+ "typedef S = { var x(get, never):Int; }; "
			+ "function f(c:C):S return c;",
			"is not public");
		expectErrorContains("with update on accessor structure",
			"typedef S = { var x(get, set):Int; }; function f(s:S):S return s with { x: 2 };",
			"This expression cannot be accessed for writing");
		expectErrorContains("method to final field",
			"class C { public function f():Int return 1; public function new() {} } "
			+ "typedef S = { final f:Void -> Int; }; function g(c:C):S return c;",
			"cannot unify final and non-final fields");
		expectErrorContains("method to (get, never) field",
			"class C { public function f():Int return 1; public function new() {} } "
			+ "typedef S = { var f(get, never):Void -> Int; }; function g(c:C):S return c;",
			"is a method but should be var");
		// Class method satisfies read-only default property fields `(default, never)` and `(default, null)`, matching Haxe 4.3.7.
		Frontend.compile("class C { public function f():Int return 1; public function new() {} } "
			+ "typedef S1 = { var f(default, never):Void -> Int; }; typedef S2 = { var f(default, null):Void -> Int; }; "
			+ "function main():Int { var c = new C(); var s1:S1 = c; var s2:S2 = c; return s1.f() + s2.f(); }");

		// Strict null safety: reading/writing accessor structure produces zero warnings (no spurious W1009),
		// and a nullable getter property is NOT treated as an immutable final field across calls.
		checkNullSafety();

		// Reverse typing order & warm rebuild with --check-reuse
		checkOrderAndWarmReuse();

		// Formatter preservation
		checkFormatter();

		Sys.println("PASS: accessor fields in structures are checked, ordered, reused, and formatted cleanly");
	}

	static function checkNullSafety():Void {
		var clean = "@:nullSafety(Strict)\n"
			+ "typedef Named = { var name(get, set):String; };\n"
			+ "class User {\n"
			+ "	var _name:String;\n"
			+ "	public var name(get, set):String;\n"
			+ "	public function new(n:String) _name = n;\n"
			+ "	function get_name():String return _name;\n"
			+ "	function set_name(v:String):String return _name = v;\n"
			+ "}\n"
			+ "@:nullSafety(Strict)\n"
			+ "function use(n:Named):String { n.name = n.name + \"!\"; return n.name; }\n"
			+ "function main():Int return use(new User(\"hi\")).byteLength();\n";
		var compiler = newCompiler(["Main.hx" => clean], false, false);
		var result = compiler.compile("Main");
		for (warning in compiler.warnings(result.moduleNames))
			throw 'Strict null safety emitted unexpected warning on accessor structure: ${warning.format()}';

		// A `(get, never):Null<String>` getter may return a different value on each call, so checking it once
		// must NOT stay narrowed across a call (unlike a `final` field).
		var unstable = "@:nullSafety(Strict)\n"
			+ "typedef Maybe = { var label(get, never):Null<String>; };\n"
			+ "function sideEffect():Void {}\n"
			+ "@:nullSafety(Strict)\n"
			+ "function read(m:Maybe):Int {\n"
			+ "	if (m.label != null) {\n"
			+ "		sideEffect();\n"
			+ "		return m.label.length;\n"
			+ "	}\n"
			+ "	return 0;\n"
			+ "}\n"
			+ "function main():Int return 0;\n";
		var failed = false;
		try {
			Frontend.compile(unstable);
		} catch (error:CompileError) {
			failed = true;
		}
		if (!failed)
			throw "Strict null safety wrongly kept narrowing of a (get, never) structure field across a call";
	}

	static function checkOrderAndWarmReuse():Void {
		var typesV1 = "typedef Readable = { var x(get, never):Int; };\n"
			+ "typedef ReadWrite = { var x(get, set):Int; };\n"
			+ "class Meter {\n"
			+ "	var raw:Int;\n"
			+ "	public var x(get, set):Int;\n"
			+ "	public function new(raw:Int) this.raw = raw;\n"
			+ "	function get_x():Int return raw * 2;\n"
			+ "	function set_x(v:Int):Int return raw = v + 1;\n"
			+ "}\n";
		var typesV2 = "typedef Readable = { var x(get, never):Int; };\n"
			+ "typedef ReadWrite = { var x(get, set):Int; };\n"
			+ "class Meter {\n"
			+ "	var raw:Int;\n"
			+ "	public var x(get, set):Int;\n"
			+ "	public function new(raw:Int) this.raw = raw;\n"
			+ "	function get_x():Int return raw * 3;\n"
			+ "	function set_x(v:Int):Int return raw = v + 2;\n"
			+ "}\n";
		var mainV1 = "import Model.Meter;\nimport Model.Readable;\nimport Model.ReadWrite;\n"
			+ "function read(r:Readable):Int return r.x;\n"
			+ "function bump(rw:ReadWrite):Int { rw.x += 5; return rw.x++; }\n"
			+ "function main():Int { var m = new Meter(4); return read(m) + bump(m); }\n";
		var mainV2 = "import Model.Meter;\nimport Model.Readable;\nimport Model.ReadWrite;\n"
			+ "function read(r:Readable):Int return r.x + 1;\n"
			+ "function bump(rw:ReadWrite):Int { rw.x += 7; return ++rw.x; }\n"
			+ "function main():Int { var m = new Meter(4); return read(m) + bump(m); }\n";

		var files:Map<String, String> = ["Model.hx" => typesV1, "Main.hx" => mainV1];

		// --reverse-typing-order must be byte-identical.
		var normalBytes = newCompiler(files, false,
			false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		var reverseBytes = newCompiler(files, false,
			true).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
		if (normalBytes.compare(reverseBytes) != 0)
			throw 'accessor structure build differed under --reverse-typing-order (${normalBytes.length} vs ${reverseBytes.length} bytes)';

		// Warm edits (body edit on Main.hx and accessor edit on Model.hx) with --check-reuse must match cold builds byte-for-byte.
		for (check in [false, true]) {
			var cur:Map<String, String> = ["Model.hx" => typesV1, "Main.hx" => mainV1];
			var session = newCompiler(cur, check, false);
			session.compile("Main");

			cur.set("Main.hx", mainV2);
			session.update("Main.hx", mainV2);
			var warm1 = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			var fresh1 = newCompiler(cur, false, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm1.compare(fresh1) != 0)
				throw 'warm body edit differed from fresh build (checkReuse=$check)';

			cur.set("Model.hx", typesV2);
			session.update("Model.hx", typesV2);
			var warm2 = session.compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			var fresh2 = newCompiler(cur, false, false).compile("Main").artifact.hashLink().hashLinkBytes().toBytes();
			if (warm2.compare(fresh2) != 0)
				throw 'warm accessor edit differed from fresh build (checkReuse=$check)';
		}
	}

	static function checkFormatter():Void {
		var sample = "typedef Accessors = {\n"
			+ "\tvar x(get, never):Int;\n"
			+ "\tvar y(get, set):Int;\n"
			+ "\tvar z(default, set):Int;\n"
			+ "\tvar w(get, default):Int;\n"
			+ "\tvar sink(never, set):Int;\n"
			+ "\tvar ?opt(get, never):String;\n"
			+ "};\n";
		var formatted = Formatter.format(sample, ProjectFormat.standard());
		if (formatted != sample)
			throw 'formatter changed canonical accessor typedef:\nexpected:\n$sample\ngot:\n$formatted';
	}

	static function newCompiler(files:Map<String, String>, checkReuse:Bool, reverseOrder:Bool):Compiler {
		var session = new Compiler("stdlib");
		session.livePatching = false;
		session.options = new CompileOptions({checkReuse: checkReuse, reverseTypingOrder: reverseOrder});
		session.addSourceRoot("stdlib");
		for (path => text in files)
			session.update(path, text);
		return session;
	}

	static function expectError(label:String, source:String, message:String):Void {
		var full = source + " function main():Int return 0;";
		try {
			Frontend.compile(full);
		} catch (error:CompileError) {
			if (error.diagnostic.message != message)
				throw '$label: expected "$message", got ${error.diagnostic.format()}';
			return;
		}
		throw '$label: expected compile error "$message"';
	}

	static function expectErrorContains(label:String, source:String, fragment:String):Void {
		var full = source.contains("function main") ? source : source + " function main():Int return 0;";
		try {
			Frontend.compile(full);
		} catch (error:CompileError) {
			if (!error.diagnostic.message.contains(fragment))
				throw '$label: expected fragment "$fragment", got ${error.diagnostic.format()}';
			return;
		}
		throw '$label: expected compile error containing "$fragment"';
	}

	static function expectUseError(label:String, declarations:String, body:String, message:String, at:String):Void {
		var source = declarations + ' function main():Int { $body return 0; }';
		try {
			Frontend.compile(source);
		} catch (error:CompileError) {
			if (error.diagnostic.message != message)
				throw '$label: expected "$message", got ${error.diagnostic.format()}';
			var after = source.removePrefix(declarations).utf8Bytes().indexOf(at);
			var expected = after < 0 ? source.utf8Bytes().indexOf(at) : declarations.byteLength() + after;
			if (error.diagnostic.span.start != expected)
				throw '$label: expected the error at "$at" ($expected), got ${error.diagnostic.format()}';
			return;
		}
		throw '$label: expected compile error "$message"';
	}
}
