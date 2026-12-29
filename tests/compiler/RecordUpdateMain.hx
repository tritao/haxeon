import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Diagnostic;

/**
 * What `value with { field: replacement }` rejects, and where: a value that is no record, a field its type does not have, one
 * written twice, a value of another type, and one null safety does not let the field take. `tests/programs/record-update.hx`
 * runs the ones it accepts.
 */
class RecordUpdateMain {
	static final TYPES = [
		"struct Point { public var x:Int; public final y:Int; public final name:String; private var hidden:Int = 0;",
		"public var twice(get, never):Int; function get_twice():Int return x * 2; }",
		"struct Pair<T> { public var first:T; public final second:T; }",
		"typedef Item = {x:Int, ?count:Int, name:String};",
		"typedef Box<T> = {value:T, label:String};",
		"class Shared { public var x:Int = 0; public function new() {} }",
		"abstract Meters(Item) {}"
	].join(" ");

	static function main():Void {
		// The base: a struct or a structure, present.
		for (type in ["app.Shared", "Int", "String", "Dynamic", "app.Meters"])
			rejects('r:$type', "r with {x: 1}", "r",
				'E1003 `with` updates a struct or an anonymous structure, not $type');
		rejects("r:Null<Item>", "r with {x: 1}", "r",
			"E1005 Null safety: Cannot update a nullable value using `with`.");
		rejects("r:Null<Point>", "r with {x: 1}", "r",
			"E1005 Null safety: Cannot update a nullable value using `with`.");
		accepts("r:Null<Item>", "r == null ? null : r with {x: 1}");

		// The fields.
		rejects("r:Item", "r with {z: 1}", "z: 1", 'has no field "z" to update using `with`');
		rejects("r:Point", "r with {x: 1, z: 1}", "z: 1", 'E1002 app.Point has no field "z" to update using `with`');
		rejects("r:Point", "r with {x: 1, x: 2}", "x: 2", 'E1001 Duplicate field "x" in `with`');
		rejects("r:Item", "r with {x: 1, name: \"\", x: 2}", "x: 2", 'E1001 Duplicate field "x" in `with`');
		rejects("r:Point", "r with {hidden: 1}", "hidden: 1", "E1030 Cannot access private field hidden");
		rejects("r:Point", "r with {twice: 1}", "twice: 1", "E1024 This expression cannot be accessed for writing");

		// The values, against the field's type: with a generic record's arguments in it.
		rejects("r:Item", "r with {x: \"a\"}", "\"a\"",
			'E1002 Type mismatch for object field "x": expected Int, got String');
		rejects("r:Point", "r with {x: \"a\"}", "\"a\"", 'E1002 Type mismatch for field "x": expected Int, got String');
		rejects("r:Point", "r with {y: \"a\"}", "\"a\"", 'E1002 Type mismatch for field "y": expected Int, got String');
		rejects("r:Box<Int>", "r with {value: \"a\"}", "\"a\"",
			'E1002 Type mismatch for object field "value": expected Int, got String');
		rejects("r:Pair<Int>", "r with {second: \"a\"}", "\"a\"",
			'E1002 Type mismatch for field "second": expected Int, got String');
		accepts("r:Box<Array<Int>>", "r with {value: []}");
		accepts("r:Item, n:Null<Int>", "r with {count: n}");
		for (type in ["Item", "Point"])
			rejects('r:$type, n:Null<String>', "r with {name: n}", null,
				"E1005 Null safety: Cannot assign nullable value here.");
		accepts("r:Item, n:Null<String>", "n == null ? r : r with {name: n}");

		// The syntax: `with` is an update only before a brace, and takes `name: value` fields.
		rejects("r:Item", "r with {x = 1}", "=", "E0002 Expected Colon, got Assign");
		accepts("with:Item", "with with {x: 1}");
		accepts("with:Item->Item, r:Item", "with(r) with {x: with(r).x}");
		accepts("r:Item", "{with: r}.with with {x: 1}");
		accepts("r:Item", "switch r with {x: 1} { case {x: 1}: r; default: r with {}; }");
		Sys.println("PASS: record updates reject what is no field of a record");
	}

	/**
	 * That typing `expression` in a function of `parameters` fails with one error that has `expected` in its
	 * `CODE message`, at the last place `at` is written when it is given.
	 */
	static function rejects(parameters:String, expression:String, at:Null<String>, expected:String):Void {
		var source = module(parameters, expression), found = analyse(source);
		if (found.length != 1)
			throw '$parameters: $expression: expected one error, got ${[for (each in found) each.format()]}';
		var diagnostic = found[0], message = diagnostic.code + " " + diagnostic.message;
		if (!message.contains(expected))
			throw '$parameters: $expression: expected "$expected", got "$message"';
		if (at != null) {
			var body = source.utf8Bytes().lastIndexOf("return ") + "return ".byteLength(),
				start = at == "r" ? body : source.utf8Bytes().lastIndexOf(at);
			if (diagnostic.span.start != start)
				throw '$parameters: $expression: expected the error at $start, got ${diagnostic.span.start}';
		}
	}

	static function accepts(parameters:String, expression:String):Void {
		var found = analyse(module(parameters, expression));
		if (found.length > 0)
			throw '$parameters: $expression: expected no error, got ${[for (each in found) each.format()]}';
	}

	static function module(parameters:String, expression:String):String
		return 'package app;\n$TYPES\nfunction update($parameters) return $expression;\n';

	static function analyse(source:String):Array<Diagnostic> {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({});
		compiler.update("app/Main.hx", source + "function main():Void {}\n");
		try {
			compiler.analyze("app.Main");
			return [];
		} catch (error:CompileError)
			return error.diagnostics;
	}
}
