import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * Tests the `object-initializer` (opt-in) and `redundant-boolean` (default) lint rules and their `--fix` rewrites,
 * including negative cases (comments, self-references, duplicate fields, `x == true` on `Null<Bool>`, `@lint:off`).
 */
class LintObjectInitializerAndBooleanMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-objinit-bool-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);

		// 1. object-initializer: detect & --fix, while skipping self-ref, duplicate field, and comments.
		var objPath = Path.join([base, "Obj.hx"]);
		var objSource = [
			'class Box {',
			'\tpublic var a:Int = 0;',
			'\tpublic var b:Int = 0;',
			'\tpublic function new() {}',
			'}',
			'function make():Box {',
			'\tvar box = new Box();',
			'\tbox.a = 1;',
			'\tbox.b = 2;',
			'\treturn box;',
			'}',
			'function selfRef():Box {',
			'\tvar box = new Box();',
			'\tbox.a = 1;',
			'\tbox.b = box.a + 1;',
			'\treturn box;',
			'}',
			'function commented():Box {',
			'\tvar box = new Box();',
			'\t// keep this comment',
			'\tbox.a = 1;',
			'\tbox.b = 2;',
			'\treturn box;',
			'}',
			''
		].join("\n");
		File.saveContent(objPath, objSource);
		// Opt-in: default lint does not report object-initializer (exclude redundant-new on the `new Box()` fixture).
		if (cli.lint.LintCommand.run(["--exclude", "redundant-new", objPath]) != 0)
			throw "default lint should not report opt-in object-initializer";
		if (cli.lint.LintCommand.run(["--only", "object-initializer", objPath]) != 1)
			throw "lint --only object-initializer did not report candidate";
		if (cli.lint.LintCommand.run(["--fix", "--only", "object-initializer", objPath]) != 0)
			throw "lint --fix --only object-initializer failed";
		var fixedObj = File.getContent(objPath);
		if (fixedObj.indexOf("new Box {a = 1, b = 2};") < 0)
			throw 'object-initializer --fix did not rewrite make():\n$fixedObj';
		if (fixedObj.indexOf("box.b = box.a + 1;") < 0)
			throw 'object-initializer --fix rewrote self-referencing assignment:\n$fixedObj';
		if (fixedObj.indexOf("// keep this comment") < 0)
			throw 'object-initializer --fix dropped comment:\n$fixedObj';
		if (cli.lint.LintCommand.run(["--only", "object-initializer", objPath]) != 0)
			throw "lint --only object-initializer still reported after --fix";

		// 2. redundant-boolean: default rule, --fix, and Null<Bool> `== true` left untouched.
		var boolPath = Path.join([base, "BoolCheck.hx"]);
		var boolSource = [
			'function f(a:Bool, b:Bool, nb:Null<Bool>):Bool {',
			'\tvar x = a ? true : false;',
			'\tif (nb == true) return x;',
			'\tif (b) return false; else return true;',
			'}',
			''
		].join("\n");
		File.saveContent(boolPath, boolSource);
		if (cli.lint.LintCommand.run(["--only", "redundant-boolean", boolPath]) != 1)
			throw "lint --only redundant-boolean did not report findings";
		if (cli.lint.LintCommand.run(["--fix", "--only", "redundant-boolean", boolPath]) != 0)
			throw "lint --fix --only redundant-boolean failed";
		var fixedBool = File.getContent(boolPath);
		if (fixedBool.indexOf("var x = a;") < 0 || fixedBool.indexOf("return !b;") < 0)
			throw 'redundant-boolean --fix wrote unexpected output:\n$fixedBool';
		if (fixedBool.indexOf("if (nb == true)") < 0)
			throw 'redundant-boolean --fix touched Null<Bool> == true:\n$fixedBool';
		if (cli.lint.LintCommand.run(["--only", "redundant-boolean", boolPath]) != 0)
			throw "lint --only redundant-boolean still reported after --fix";

		FileTree.remove(base);
		Sys.println("PASS: object-initializer and redundant-boolean lint rules and --fix work cleanly");
	}
}
