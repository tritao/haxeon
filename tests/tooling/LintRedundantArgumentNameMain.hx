import haxe.io.Path;
import lint.LintCommand;
import std.fs.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * `haxeon lint` reports a call argument written `name: name`, and `--fix` writes it `name:`. An argument that passes anything
 * else under that name (`name: name.field`, `name: name + 1`), an argument of another name, and an object literal's field are
 * left as they are. A character before the argument that takes more than one UTF-8 byte must not move the cut. An argument in
 * either branch of an inline `#if`, which the compiler's lexer cannot read, is found.
 */
class LintRedundantArgumentNameMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"),
			"lint-redundant-argument-name-" + Std.random(0x7fffffff)]);
		FileSystem.createDirectory(base);
		var path = Path.join([base, "Main.hx"]);
		var kept = 'make(enabled: enabled.value, count: count + 1, other: enabled, {enabled: enabled});\n';
		var branches = '\t#if haxeon make(rows: rows) #else make(cells: cells) #end;\n';
		File.saveContent(path,
			'function main() {\n\tmake("é→", enabled: enabled, onSubmit: onSubmit);\n$branches\t$kept}\n');
		if (LintCommand.run(["--only", "redundant-argument-name", path]) != 1)
			throw "lint did not report enabled: enabled";
		if (LintCommand.run(["--fix", "--only", "redundant-argument-name", path]) != 0)
			throw "lint --fix failed";
		var fixed = File.getContent(path);
		var fixedBranches = '\t#if haxeon make(rows:) #else make(cells:) #end;\n';
		if (fixed != 'function main() {\n\tmake("é→", enabled:, onSubmit:);\n$fixedBranches\t$kept}\n')
			throw 'lint --fix wrote: $fixed';
		if (LintCommand.run(["--only", "redundant-argument-name", path]) != 0)
			throw "lint reported the short form";
		FileTree.removeAll(base).unwrap();
		Sys.println("PASS: lint writes a call argument name: name as name:, and leaves every other argument");
	}
}
