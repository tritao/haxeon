import compiler.core.Paths;
import lint.LintCommand;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;

/**
 * `haxeon lint` reports `values.resize(0)`, and `--fix` writes it `values.truncate(0)`. A `resize` to any other length, a call
 * of a function named `resize`, and `resize(0)` in a file that turns the rule off are left as they are. A call in either branch
 * of an inline `#if`, which the compiler's lexer cannot read, is found.
 */
class LintResizeToEmptyMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-resize-to-empty-" + SystemRandom.next(0x7fffffff)]);
		HostFiles.createDirectory(base);
		var path = Paths.join([base, "Main.hx"]);
		var kept = '\tvalues.resize(count);\n\tvalues.resize(1);\n\tresize(0);\n';
		var branches = '\t#if haxeon cells.resize(0) #else rows.resize(0) #end;\n';
		HostFiles.writeText(path,
			'function main() {\n\tvalues.resize(0);\n\tthis.rows.resize( 0 );\n$branches$kept}\n');
		if (LintCommand.run(["--only", "resize-to-empty", path]) != 1)
			throw "lint did not report resize(0)";
		if (LintCommand.run(["--fix", "--only", "resize-to-empty", path]) != 0)
			throw "lint --fix failed";
		var fixed = HostFiles.readText(path);
		var fixedBranches = '\t#if haxeon cells.truncate(0) #else rows.truncate(0) #end;\n';
		if (fixed != 'function main() {\n\tvalues.truncate(0);\n\tthis.rows.truncate( 0 );\n$fixedBranches$kept}\n')
			throw 'lint --fix wrote: $fixed';
		if (LintCommand.run(["--only", "resize-to-empty", path]) != 0)
			throw "lint reported truncate(0)";
		var off = Paths.join([base, "Off.hx"]);
		HostFiles.writeText(off,
			'// @lint:off resize-to-empty: the subject of this test\nfunction main() {\n\tvalues.resize(0);\n}\n');
		if (LintCommand.run(["--only", "resize-to-empty", off]) != 0)
			throw "lint reported resize(0) in a file that turns the rule off";
		FileTree.removeAll(base).unwrap();
		println("PASS: lint writes resize(0) as truncate(0), and leaves every other resize");
	}
}
