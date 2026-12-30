import compiler.core.Paths;
import lint.LintCommand;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;

/**
 * `haxeon lint` reports a call argument written `name: name`, and `--fix` writes it `name:`. An argument that passes anything
 * else under that name (`name: name.field`, `name: name + 1`), an argument of another name, and an object literal's field are
 * left as they are. A character before the argument that takes more than one UTF-8 byte must not move the cut. An argument in
 * either branch of an inline `#if`, which the compiler's lexer cannot read, is found.
 */
class LintRedundantArgumentNameMain {
	static function main():Void {
		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"lint-redundant-argument-name-" + SystemRandom.next(0x7fffffff)
		]);
		HostFiles.createDirectory(base);
		var path = Paths.join([base, "Main.hx"]);
		var kept = 'make(enabled: enabled.value, count: count + 1, other: enabled, {enabled: enabled});\n';
		var branches = '\t#if haxeon make(rows: rows) #else make(cells: cells) #end;\n';
		HostFiles.writeText(path,
			'function main() {\n\tmake("é→", enabled: enabled, onSubmit: onSubmit);\n$branches\t$kept}\n');
		if (LintCommand.run(["--only", "redundant-argument-name", path]) != 1)
			throw "lint did not report enabled: enabled";
		if (LintCommand.run(["--fix", "--only", "redundant-argument-name", path]) != 0)
			throw "lint --fix failed";
		var fixed = HostFiles.readText(path);
		var fixedBranches = '\t#if haxeon make(rows:) #else make(cells:) #end;\n';
		if (fixed != 'function main() {\n\tmake("é→", enabled:, onSubmit:);\n$fixedBranches\t$kept}\n')
			throw 'lint --fix wrote: $fixed';
		if (LintCommand.run(["--only", "redundant-argument-name", path]) != 0)
			throw "lint reported the short form";
		FileTree.removeAll(base).unwrap();
		println("PASS: lint writes a call argument name: name as name:, and leaves every other argument");
	}
}
