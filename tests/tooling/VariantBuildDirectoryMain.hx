import build.execution.ActionFingerprint;
import build.execution.ActionId;
import build.execution.ExecutionAction;
import compiler.core.Paths;
import driver.NamedMains;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import project.PackageManifest;
import project.ProjectDiscovery;
import runtime.SystemRandom;
import runtime.ValueText;
import std.fs.FileTree;
import std.process.Child;
import std.process.ChildCapture;
import std.process.Environment;

/** A started `haxeon` and what it prints. */
private typedef Running = {
	final child:Child;
	final capture:ChildCapture;
}

/**
 * Projects that share a directory build apart: an alternate manifest (`haxeon.checks.toml`, `haxeon-checks.toml`) that names no
 * `outputDir` builds into `build/checks`, and haxeon.toml into `build`, as before.
 */
class VariantBuildDirectoryMain {
	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_COMPILER_SERVER"]);
		checkNames();
		var base = Paths.join([HostFiles.absolutePath("out"), "variant-build-" + SystemRandom.next(0x7fffffff)]);
		checkFingerprint(Paths.join([base, "fingerprint"]));
		checkBuilds(Paths.join([base, "builds"]));
		FileTree.removeAll(base).unwrap();
		println("PASS: alternate manifests in one directory build into directories of their own");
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
				var toml = Paths.extension(name) == "toml";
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
		var buildRoot = Paths.join([root, "build/one"]),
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
			equal(ProjectDiscovery.discover(Paths.join([root, names[index]])).buildDirectory,
				Paths.normalize(Paths.join([root, directories[index]])), 'the build directory of ${names[index]}');
		}
		// All at once: each writes its own module, though they are one package name in one directory.
		for (command in ["check", "build"]) {
			var running = [for (name in names) start([command, "--project", Paths.join([root, name])])];
			for (index in 0...running.length)
				finish(running[index], '$command ${names[index]}');
		}
		for (index in 0...names.length) {
			if (!HostFiles.exists(Paths.join([root, directories[index], "host/main.hl"])))
				throw '${names[index]} wrote no module in ${directories[index]}';
			var output = finish(start(["run", "--project", Paths.join([root, names[index]])]), 'run ${names[index]}');
			if (!output.contains('program $index'))
				throw 'Expected the program of ${names[index]}, got:\n$output';
		}
		// Cleaning a variant leaves the others' builds.
		finish(start(["clean", "--project", Paths.join([root, names[2]])]), "clean");
		for (index in 0...names.length)
			equal(ValueText.of(HostFiles.exists(Paths.join([root, directories[index]]))), ValueText.of(index != 2),
				'${directories[index]} after cleaning build/checks');
	}

	/** Starts `haxeon` and captures what it prints from the start, so that several can run at once. */
	static function start(arguments:Array<String>):Running {
		Environment.setVariable("HAXEON_COMPILER_SERVER", "0");
		var child = ProcessStatus.start(Paths.join([
			Needed.present(Environment.variable("HAXEON_SDK"), "HAXEON_SDK"),
			"bin",
			HostSystem.systemName() == "Windows" ? "haxeon.exe" : "haxeon"
		]), arguments);
		return {child: child, capture: new ChildCapture(child)};
	}

	static function finish(running:Running, what:String):String {
		var status = switch running.capture.finish() {
			case Ok(exited): exited.exitCode();
			case Err(error): throw 'haxeon $what: ${error.describe()}';
		};
		var output = running.capture.outputBytes().toString() + running.capture.errorBytes().toString();
		running.child.close();
		if (status != 0)
			throw 'haxeon $what: status $status and:\n$output';
		return output;
	}

	static function equal(actual:String, expected:String, what:String):Void
		if (actual != expected)
			throw 'Expected $what to be "$expected", got "$actual"';

	static function write(root:String, relative:String, text:String):Void {
		var path = Paths.join([root, relative]);
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}
}
