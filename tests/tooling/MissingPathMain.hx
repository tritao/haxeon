import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import project.MissingPath;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * A missing path a manifest names is reported with its cause when it lies in a git submodule that was never initialized: an empty
 * directory its repository's .gitmodules lists, found also through a symlinked tree (as the example builds link vendor/).
 */
class MissingPathMain {
	static function main():Void {
		var root = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			'haxeon-missing-path-${SystemRandom.next(1000000)}'
		]),
			repository = Paths.join([root, "repository"]);
		HostFiles.createDirectory(Paths.join([repository, "vendor", "kit"]));
		HostFiles.createDirectory(Paths.join([repository, "vendor", "filled"]));
		HostFiles.writeText(Paths.join([repository, "vendor", "filled", "present.txt"]), "x");
		HostFiles.writeText(Paths.join([repository, ".gitmodules"]),
			'[submodule "vendor/kit"]\n\tpath = vendor/kit\n\turl = https://example.invalid/kit.git\n'
			+ '[submodule "vendor/filled"]\n\tpath = vendor/filled\n\turl = https://example.invalid/filled.git\n');
		var plain = MissingPath.describe("Native input", Paths.join([repository, "elsewhere", "CMakeLists.txt"]));
		if (plain.contains("not initialized"))
			throw 'A path outside any submodule was reported as one: $plain';
		var inKit = MissingPath.describe("Native input", Paths.join([repository, "vendor", "kit", "CMakeLists.txt"]));
		if (!inKit.contains("vendor/kit is a git submodule that is not initialized")
			|| !inKit.contains("git submodule update --init vendor/kit"))
			throw 'An uninitialized submodule was not named: $inKit';
		var filled = MissingPath.describe("Native input", Paths.join([repository, "vendor", "filled", "missing.txt"]));
		if (filled.contains("not initialized"))
			throw 'A missing file in an initialized submodule was blamed on it: $filled';
		// The example builds link the checkout's vendor/ into a tree of their own.
		var tree = Paths.join([root, "tree"]);
		HostFiles.createDirectory(tree);
		if (HostSystem.systemName() != "Windows") {
			ProcessStatus.run("ln", ["-s", Paths.join([repository, "vendor"]), Paths.join([tree, "vendor"])]);
			var linked = MissingPath.describe("Native input", Paths.join([tree, "vendor", "kit", "CMakeLists.txt"]));
			if (!linked.contains("vendor/kit is a git submodule that is not initialized"))
				throw 'An uninitialized submodule reached through a symlink was not named: $linked';
		}
		ProcessStatus.run("rm", ["-rf", root]);
		println("PASS: a missing path in an uninitialized submodule names the submodule and the command that initializes it");
	}
}
