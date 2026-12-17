import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint` reports `values.resize(0)`, and `--fix` writes it `values.truncate(0)`. A `resize` to any other length, a call
 * of a function named `resize`, and `resize(0)` in a file that turns the rule off are left as they are. A call in either branch
 * of an inline `#if`, which the compiler's lexer cannot read, is found.
 */
class LintResizeToEmptyMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-resize-to-empty-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		var path = Path.join([base, "Main.hx"]);
		var kept = '\tvalues.resize(count);\n\tvalues.resize(1);\n\tresize(0);\n';
		var branches = '\t#if haxeon cells.resize(0) #else rows.resize(0) #end;\n';
		File.saveContent(path, 'function main() {\n\tvalues.resize(0);\n\tthis.rows.resize( 0 );\n$branches$kept}\n');
		if (cli.lint.LintCommand.run(["--only", "resize-to-empty", path]) != 1)
			throw "lint did not report resize(0)";
		if (cli.lint.LintCommand.run(["--fix", "--only", "resize-to-empty", path]) != 0)
			throw "lint --fix failed";
		var fixed = File.getContent(path);
		var fixedBranches = '\t#if haxeon cells.truncate(0) #else rows.truncate(0) #end;\n';
		if (fixed != 'function main() {\n\tvalues.truncate(0);\n\tthis.rows.truncate( 0 );\n$fixedBranches$kept}\n')
			throw 'lint --fix wrote: $fixed';
		if (cli.lint.LintCommand.run(["--only", "resize-to-empty", path]) != 0)
			throw "lint reported truncate(0)";
		var off = Path.join([base, "Off.hx"]);
		File.saveContent(off,
			'// @lint:off resize-to-empty: the subject of this test\nfunction main() {\n\tvalues.resize(0);\n}\n');
		if (cli.lint.LintCommand.run(["--only", "resize-to-empty", off]) != 0)
			throw "lint reported resize(0) in a file that turns the rule off";
		FileTree.remove(base);
		Sys.println("PASS: lint writes resize(0) as truncate(0), and leaves every other resize");
	}
}
