import compiler.core.Paths;
import lint.LintCommand;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;

/**
 * `haxeon lint --fix` edits at token offsets, which count UTF-8 bytes, while a Haxe string index counts characters. With
 * characters of two and three bytes before every edit, removing an unused import, sorting the imports left and shortening an
 * argument must each still cut exactly what they mean to, together in one file.
 */
class LintFixNonAsciiMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-fix-non-ascii-" + SystemRandom.next(0x7fffffff)]);
		for (module in ["a.Alpha", "a.Unused", "zz.Zed"]) {
			var parts = module.split(".");
			HostFiles.createDirectory(Paths.join([base, parts[0]]));
			HostFiles.writeText(Paths.join([base, parts[0], parts[1] + ".hx"]),
				'package ${parts[0]};\nclass ${parts[1]} {}\n');
		}
		var path = Paths.join([base, "Main.hx"]);
		var body = 'function main() { Zed(); Alpha(); make("é", enabled: enabled); }\n';
		HostFiles.writeText(path, '// Größe → ü\nimport zz.Zed;\nimport a.Unused;\nimport a.Alpha;\n\n$body');
		if (LintCommand.run(["--fix", path]) != 0)
			throw "lint --fix failed";
		var fixed = HostFiles.readText(path),
			wanted =
				'// Größe → ü\nimport a.Alpha;\nimport zz.Zed;\n\n${body.replace("enabled: enabled", "enabled:")}';
		if (fixed != wanted)
			throw 'lint --fix wrote:\n$fixed';
		FileTree.removeAll(base).unwrap();
		println("PASS: lint --fix removes, sorts and shortens at the right place after non-ASCII text");
	}
}
