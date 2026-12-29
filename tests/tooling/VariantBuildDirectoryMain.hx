import driver.NamedMains;
import build.execution.ActionFingerprint;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import haxe.io.Path;
import project.PackageManifest;
import project.ProjectDiscovery;
import std.fs.FileTree;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

/**
 * Projects that share a directory build apart: an alternate manifest (`haxeon.checks.toml`, `haxeon-checks.toml`) that names no
 * `outputDir` builds into `build/checks`, and haxeon.toml into `build`, as before.
 */
class VariantBuildDirectoryMain {
	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_COMPILER_SERVER"]);
		checkNames();
		var base = Path.join([FileSystem.absolutePath("out"), "variant-build-" + Std.random(0x7fffffff)]);
		checkFingerprint(Path.join([base, "fingerprint"]));
		checkBuilds(Path.join([base, "builds"]));
		FileTree.removeAll(base).unwrap();
		Sys.println("PASS: alternate manifests in one directory build into directories of their own");
		restore();
	}

	static function checkNames():Void {
		for (name => expected in [
			"haxeon.toml" => "build",
			"haxeon.json" => "build",
			"haxeon.sheet-press.toml" => "build/sheet-press",
			"haxeon.checks.toml" => "build/checks",
			"haxeon.checks.json" => "build/checks",
			"haxeon-robotkit.toml" => "build/robotkit",
			"haxeon.v1.2.toml" => "build/v1.2",
			// The SDK's description, names that are no variant, and one that would climb out of the build directory.
			"haxeon-sdk.toml" => "build",
			"haxeon..toml" => "build",
			"haxeon....toml" => "build",
			"haxeonchecks.toml" => "build",
			"other.toml" => "build"
		])
			for (directory in ["app/", "/work/app/"]) {
				equal(PackageManifest.defaultOutputDir(directory + name), expected, directory + name);
				var toml = Path.extension(name) == "toml";
				equal(PackageManifest.parse(directory + name, toml ? "version = 1\n" : '{"version":1}').outputDir,
					expected, 'the outputDir of $directory$name');
				equal(PackageManifest.parse(directory + name,
					toml ? 'version = 1\noutputDir = "own"\n' : '{"version":1,"outputDir":"own"}').outputDir, "own",
					'an explicit outputDir in $directory$name');
			}
	}

	/** What one variant builds is no input of another, also in a directory without a haxeon.toml. */
	static function checkFingerprint(root:String):Void {
		write(root, "haxeon.one.toml", "version = 1\n");
		write(root, "haxeon.two.toml", "version = 1\n");
		var buildRoot = Path.join([root, "build/one"]),
			action = new ExecutionAction(new ActionId("probe"), [], [root], [], "Probe", Process("true", [], root, []));
		function fingerprint():String
			return ActionFingerprint.compute(action, buildRoot, "host", []);
		write(root, "build/one/state", "one");
		var before = fingerprint();
		write(root, "build/two/state", "two");
		equal(fingerprint(), before, "a fingerprint after another variant's build");
	}

	static function checkBuilds(root:String):Void {
		var names = ["haxeon.toml", "haxeon.sheet-press.toml", "haxeon.checks.toml"],
			directories = ["build", "build/sheet-press", "build/checks"];
		for (index in 0...names.length) {
			write(root, names[index],
				'version = 1\nentry = "Main$index"\nsourceRoots = ["src$index"]\n\n[package]\nname = "demo"\n');
			write(root, 'src$index/Main$index.hx', 'function main():Void\n\tprintln("program $index");\n');
			equal(ProjectDiscovery.discover(Path.join([root, names[index]])).buildDirectory,
				Path.normalize(Path.join([root, directories[index]])), 'the build directory of ${names[index]}');
		}
		// All at once: each writes its own module, though they are one package name in one directory.
		for (command in ["check", "build"]) {
			var running = [for (name in names) start([command, "--project", Path.join([root, name])])];
			for (index in 0...running.length)
				finish(running[index], '$command ${names[index]}');
		}
		for (index in 0...names.length) {
			if (!FileSystem.exists(Path.join([root, directories[index], "host/main.hl"])))
				throw '${names[index]} wrote no module in ${directories[index]}';
			var output = finish(start(["run", "--project", Path.join([root, names[index]])]), 'run ${names[index]}');
			if (output.indexOf('program $index') < 0)
				throw 'Expected the program of ${names[index]}, got:\n$output';
		}
		// Cleaning a variant leaves the others' builds.
		finish(start(["clean", "--project", Path.join([root, names[2]])]), "clean");
		for (index in 0...names.length)
			equal(Std.string(FileSystem.exists(Path.join([root, directories[index]]))), Std.string(index != 2),
				'${directories[index]} after cleaning build/checks');
	}

	static function start(arguments:Array<String>):Process {
		Sys.putEnv("HAXEON_COMPILER_SERVER", "0");
		return new Process(Path.join([
			Needed.present(Sys.getEnv("HAXEON_SDK"), "HAXEON_SDK"),
			"bin",
			Sys.systemName() == "Windows" ? "haxeon.exe" : "haxeon"
		]), arguments);
	}

	static function finish(process:Process, what:String):String {
		var output = process.stdout.readAll().toString() + process.stderr.readAll().toString(),
			status = process.exitCode();
		process.close();
		if (status != 0)
			throw 'haxeon $what: status $status and:\n$output';
		return output;
	}

	static function equal(actual:String, expected:String, what:String):Void
		if (actual != expected)
			throw 'Expected $what to be "$expected", got "$actual"';

	static function write(root:String, relative:String, text:String):Void {
		var path = Path.join([root, relative]);
		FileSystem.createDirectory(Path.directory(path));
		File.saveContent(path, text);
	}
}
