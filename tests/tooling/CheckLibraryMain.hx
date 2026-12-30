import compiler.core.Paths;
import driver.NamedMains;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.process.Environment;

/**
 * `haxeon check` of a library, a manifest that names no `entry`: it types every module under the package's `sourceRoots`, with the
 * package's `rootPackage`, `defines`, `warningsAsErrors` and dependencies. `--project` takes the manifest or its directory. A build
 * and a run still need an entry.
 */
class CheckLibraryMain {
	static final CIRCLE =
		'package demo.shapes;\n\nimport demo.base.Base;\n\nclass Circle {\n\tpublic static function radius():Int\n'
		+ '\t\treturn #if shapes_define Base.one() #else "the define is missing" #end;\n}\n';

	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_COMPILER_SERVER"]);
		var base = Paths.join([HostFiles.absolutePath("out"), "check-library-" + SystemRandom.next(0x7fffffff)]),
			library = Paths.join([base, "shapes"]),
			manifest = Paths.join([library, "haxeon.toml"]);
		write(base, "base/haxeon.toml", 'version = 1\nrootPackage = "demo.base"\n\n[package]\nname = "base"\n');
		write(base, "base/src/Base.hx",
			"package demo.base;\n\nclass Base {\n\tpublic static function one():Int\n\t\treturn 1;\n}\n");
		write(base, "shapes/haxeon.toml",
			'version = 1\nrootPackage = "demo.shapes"\nsourceRoots = ["src", "more"]\ndefines = ["shapes_define"]\n'
			+ 'warningsAsErrors = true\n\n[package]\nname = "shapes"\n\n[dependencies]\nbase = { path = "../base" }\n');
		write(base, "shapes/src/Circle.hx", CIRCLE);
		write(base, "shapes/more/sub/Square.hx", "package demo.shapes.sub;\n\nclass Square {}\n");

		expect(["check", "--project", library], 0, "No errors");
		// Nothing reaches these modules but the check of the whole package, from both roots.
		write(base, "shapes/src/Bad.hx",
			"package demo.shapes;\n\nclass Bad {\n\tstatic function text():Int\n\t\treturn \"text\";\n}\n");
		write(base, "shapes/more/sub/Square.hx",
			"package demo.shapes.sub;\n\nclass Square {\n\tstatic function side():Int\n\t\treturn true;\n}\n");
		var errors = expect(["check", "--project", manifest], 1, "Bad.hx:5:");
		if (!errors.contains("Square.hx:5:"))
			throw 'Expected an error in each source root, got:\n$errors';
		HostFiles.deleteFile(Paths.join([library, "src/Bad.hx"]));
		write(base, "shapes/more/sub/Square.hx",
			"package demo.shapes.sub;\n\nclass Square {\n\tstatic function side():Void {\n\t\tvar unused = 1;\n\t}\n}\n");
		expect(["check", "--project", manifest], 1, "W1005");
		write(base, "shapes/more/sub/Square.hx", "package demo.shapes.sub;\n\nclass Square {}\n");

		for (command in ["build", "run"])
			expect([command, "--project", library], 1, 'must declare an "entry"');
		write(base, "empty/haxeon.toml", 'version = 1\n\n[package]\nname = "empty"\n');
		HostFiles.createDirectory(Paths.join([base, "empty/src"]));
		expect(["check", "--project", Paths.join([base, "empty"])], 1, "has nothing to check");
		expect(["check", "--project", Paths.join([base, "absent"])], 2, "Project file not found");
		FileTree.removeAll(base).unwrap();
		println("PASS: haxeon check types every module of a library without an entry");
		restore();
	}

	/** Runs `haxeon` and returns what it printed, which must hold `fragment`. */
	static function expect(arguments:Array<String>, status:Int, fragment:String):String {
		var launcher = Paths.join([
			Needed.present(Environment.variable("HAXEON_SDK"), "HAXEON_SDK"),
			"bin",
			HostSystem.systemName() == "Windows" ? "haxeon.exe" : "haxeon"
		]);
		Environment.setVariable("HAXEON_COMPILER_SERVER", "0");
		var process = ProcessStatus.start(launcher, arguments),
			output = ProcessStatus.readAll(ProcessStatus.output(process)).toString()
				+ ProcessStatus.readAll(ProcessStatus.errors(process)).toString(),
			exited = ProcessStatus.wait(process);
		process.close();
		if (exited != status || !output.contains(fragment))
			throw 'haxeon ${arguments.join(" ")}: expected status $status and "$fragment", got $exited and:\n$output';
		return output;
	}

	static function write(base:String, relative:String, text:String):Void {
		var path = Paths.join([base, relative]);
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}
}
