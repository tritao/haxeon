import compiler.formatter.FormatToken.FormatTokenTools;
import compiler.service.SharedMutableStatics;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint --only shared-mutable-static` names each static that can change and does not say why it may be shared: a
 * `static var` with storage, a module-level `var`, and a `static final` or module-level `final` that starts as an empty or new
 * container. It leaves constants, other objects, read-only finals, properties without storage, fields, locals, declarations
 * with a reason, and a file that turns the rule off. The rule is opt-in and has no fix.
 */
class LintSharedMutableStaticMain {
	static function main():Void {
		var reported = names([
			"var counter = 0;",
			"final registry = new Map<String, Int>();",
			"class Store {",
			"\tstatic var count = 0;",
			"\tpublic static var hooks:Array<Int>;",
			"\t@:keep static var kept:Int;",
			"\tstatic final cache:Map<String, Int> = [];",
			"\tstatic final buffer = new StringBuf();",
			"\tstatic final byName = new haxe.ds.StringMap<Int>();",
			"\tstatic var stored(default, null):Int = 0;",
			"\t@:isVar static var backed(get, set):Int;",
			"\t#if haxeon static final cells = new Array<Int>(); #else static final rows = []; #end",
			"\t@:processWide(\"\") static var emptyReason:Int;",
			"\tstatic function get_backed() return backed;",
			"\tstatic function set_backed(value) return backed = value;",
			"}"
		]);
		expect(reported, [
			"var counter", "final registry", "var count", "var hooks", "var kept", "final cache", "final buffer",
			"final byName", "var stored",
			"var backed", "final cells", "final rows", "var emptyReason"
		]);
		var kept = names([
			"inline final LIMIT = 4;",
			"final names = [\"a\", \"b\"];",
			"class Store {",
			"\tstatic inline var MAX = 8;",
			"\tstatic final TABLE = [1, 2, 3];",
			"\tstatic final pattern = ~/a+/;",
			"\tstatic final origin = new Span(0, 0);",
			"\tstatic final empty:haxe.ds.ReadOnlyArray<Int> = [];",
			"\tstatic final none:ReadOnlyMap<String, Int> = new Map();",
			"\tstatic var size(get, never):Int;",
			"\t@:processWide(\"interned for the process\") static final table = new Map<String, Int>();",
			"\t@:threadScoped(\"set and cleared by each job\")",
			"\t@:keep",
			"\tstatic var current:Null<Int>;",
			"\tvar field = 0;",
			"\tfinal items:Array<Int> = [];",
			"\tstatic function get_size() return 0;",
			"\tfunction run() {",
			"\t\tvar local = [];",
			"\t\tfinal made = new Map<String, Int>();",
			"\t}",
			"}",
			"typedef Shape = {",
			"\tvar width:Int;",
			"}"
		]);
		expect(kept, []);

		var base = Path.join([FileSystem.absolutePath("out"), "lint-shared-mutable-static-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		var path = Path.join([base, "Store.hx"]);
		File.saveContent(path, "class Store {\n\tstatic var count = 0;\n}\n");
		if (cli.lint.LintCommand.run(["--only", "shared-mutable-static", path]) != 1)
			throw "lint did not report a shared static var";
		if (cli.lint.LintCommand.run([path]) != 0)
			throw "the opt-in rule ran without --only";
		var refused = try {
			cli.lint.LintCommand.run(["--fix", "--only", "shared-mutable-static", path]);
			false;
		} catch (_:compiler.core.InternalError) true;
		if (!refused)
			throw "lint --fix accepted a rule that has no fix";
		var off = Path.join([base, "Off.hx"]);
		File.saveContent(off,
			"// @lint:off shared-mutable-static: the subject of this test\nclass Off {\n\tstatic var count = 0;\n}\n");
		if (cli.lint.LintCommand.run(["--only", "shared-mutable-static", off]) != 0)
			throw "lint reported a static in a file that turns the rule off";
		FileTree.remove(base);
		Sys.println("PASS: lint names the statics that can change without saying why, and leaves the rest");
	}

	static function names(lines:Array<String>):Array<String>
		return [
			for (found in SharedMutableStatics.find(FormatTokenTools.code("Test.hx", lines.join("\n") + "\n")))
				'${found.kind} ${found.name}'
		];

	static function expect(actual:Array<String>, expected:Array<String>):Void
		if (actual.join(", ") != expected.join(", "))
			throw 'found [${actual.join(", ")}], expected [${expected.join(", ")}]';
}
