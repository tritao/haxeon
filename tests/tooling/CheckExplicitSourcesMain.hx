import compiler.core.Paths;
import driver.NamedMains;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.process.Environment;

/**
 * A package that lists its `sources` is checked and built from those files and what they import, not from everything under its
 * `sourceRoots`, which other programs may share: neither a check nor a build of a program that depends on it, nor a check of the
 * package as a library, reads an unrelated file there. A package that lists none is still checked whole.
 */
class CheckExplicitSourcesMain {
	static final BROKEN = '\tpublic static function broken():Int\n\t\treturn "text";\n';

	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_COMPILER_SERVER"]);
		var base = Paths.join([
			HostFiles.absolutePath("out"),
			"check-explicit-sources-" + SystemRandom.next(0x7fffffff)
		]);
		try {
			run(base);
		} catch (error:Exception) {
			FileTree.removeAll(base).unwrap();
			throw error;
		}
		FileTree.removeAll(base).unwrap();
		println("PASS: a package that lists its sources is checked and built from them, not from all of its source roots");
		restore();
	}

	static function run(base:String):Void {
		// `tool` shares its roots unscoped, as the SDK's compiler package does; `kit` scopes them to its own name, under
		// which a build finds the package's unit.
		write(base, "tool/haxeon.toml",
			'version = 1\nsources = ["../shared/comp/Compiler.hx"]\nsourceRoots = ["../shared"]\n'
			+ 'scopeSourceRoots = false\n\n[package]\nname = "tool"\n');
		source(base, "shared/comp/Compiler.hx", "comp", "Compiler", "Helper.value()");
		source(base, "shared/comp/Helper.hx", "comp", "Helper", "1");
		write(base, "shared/other/Unrelated.hx", 'package other;\n\nclass Unrelated {\n$BROKEN}\n');
		write(base, "kit/haxeon.toml", 'version = 1\nsources = ["src/Api.hx"]\n\n[package]\nname = "kit"\n');
		source(base, "kit/src/Api.hx", "kit", "Api", "2");
		write(base, "kit/src/Unrelated.hx", 'package kit;\n\nclass Unrelated {\n$BROKEN}\n');
		write(base, "plain/haxeon.toml", 'version = 1\n\n[package]\nname = "plain"\n');
		source(base, "plain/src/Used.hx", "plain", "Used", "3");
		write(base, "app/haxeon.toml",
			'version = 1\nentry = "Main"\nwarningsAsErrors = true\n\n[package]\nname = "app"\n\n[dependencies]\n'
			+ 'tool = { path = "../tool" }\nkit = { path = "../kit" }\nplain = { path = "../plain" }\n');
		write(base, "app/src/Main.hx",
			"import kit.Api;\nimport plain.Used;\n\nfunction main():Void\n\tprintln(Api.value() + Used.value());\n");
		var app = Paths.join([base, "app"]),
			tool = Paths.join([base, "tool"]),
			kit = Paths.join([base, "kit"]);

		for (project in [app, tool, kit])
			expect(["check", "--project", project], 0, "No errors");
		expect(["build", "--project", app], 0, "main.hl");

		// The listed file and what it imports are checked, though nothing the program's entry reaches imports them.
		source(base, "shared/comp/Helper.hx", "comp", "Helper", '"text"');
		for (project in [app, tool])
			expect(["check", "--project", project], 1, "Helper.hx:5:");
		source(base, "shared/comp/Helper.hx", "comp", "Helper", "1");
		source(base, "shared/comp/Compiler.hx", "comp", "Compiler", '"text"');
		for (project in [app, tool])
			expect(["check", "--project", project], 1, "Compiler.hx:5:");
		source(base, "shared/comp/Compiler.hx", "comp", "Compiler", "Helper.value()");

		source(base, "kit/src/Api.hx", "kit", "Api", "2", "var unused = 1;");
		for (command in ["check", "build"])
			expect([command, "--project", app], 1, "W1005");
		source(base, "kit/src/Api.hx", "kit", "Api", "2");

		// Without `sources`, every module of the package's roots is its own.
		write(base, "plain/src/Unused.hx", 'package plain;\n\nclass Unused {\n$BROKEN}\n');
		expect(["check", "--project", app], 1, "Unused.hx:5:");
	}

	/** Writes a class whose `value` returns `result`, on line 5 when nothing comes before it. */
	static function source(base:String, relative:String, packageName:String, name:String, result:String,
			statement:String = ""):Void
		write(base, relative,
			'package $packageName;\n\nclass $name {\n\tpublic static function value():Int {$statement\n'
			+ '\t\treturn $result;\n\t}\n}\n');

	/** Runs `haxeon` and returns what it printed, which must hold `fragment`. */
	static function expect(arguments:Array<String>, status:Int, fragment:String):Void {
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
	}

	static function write(base:String, relative:String, text:String):Void {
		var path = Paths.join([base, relative]);
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}
}
