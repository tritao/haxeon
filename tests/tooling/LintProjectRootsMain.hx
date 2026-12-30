import compiler.core.Paths;
import lint.LintCommand;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;

/**
 * `haxeon lint` resolves each file's imports against its own project, so a file gets the same answer alone or listed after files
 * from other packages. Here the app imports a dependency's module that declares a name another import also brings in, so the run
 * must not be sorted; that is only visible through the dependency's source root, which the app's manifest names.
 */
class LintProjectRootsMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-project-roots-" + SystemRandom.next(0x7fffffff)]);
		for (directory in ["dep/src/kit", "app/src/app", "app/src/other"])
			HostFiles.createDirectory(Paths.join([base, directory]));
		write(base, "dep/haxeon.toml", 'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "kit"\n');
		write(base, "dep/src/kit/Shapes.hx",
			"package kit; class Circle { public function new() {} } class Square { public function new() {} }");
		write(base, "app/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "app"\n\n[dependencies]\nkit = { path = "../dep" }\n');
		write(base, "app/src/other/Circle.hx", "package other; class Circle { public function new() {} }");
		var main = "package app;\n\nimport other.Circle;\nimport kit.Shapes;\n\nfunction main() {}\n";
		write(base, "app/src/app/Main.hx", main);
		var mainPath = Paths.join([base, "app/src/app/Main.hx"]),
			dependencyFile = Paths.join([
				base,
				"dep/src/kit/Shapes.hx"
			]);
		for (arguments in [[mainPath], [dependencyFile, mainPath], [mainPath, dependencyFile]]) {
			var status = LintCommand.run(["--fix", "--only", "import-order"].concat(arguments));
			if (status != 0 || HostFiles.readText(mainPath) != main)
				throw 'lint sorted a run whose order decides what Circle means (files: ${arguments.length})';
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: lint resolves each file against its own project, whatever else is listed");
	}

	static function write(base:String, relative:String, text:String):Void
		HostFiles.writeText(Paths.join([base, relative]), text);

}
