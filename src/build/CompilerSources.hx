package build;

import haxe.io.Path;
import sys.FileSystem;

/**
 * Where the compiler's own sources are, and how a program is built from them: the `src` directory and the portable package beside
 * it (`lib/haxeon-io`). Every place that builds or fingerprints the compiler asks here, so the class path is written once.
 * `common.hxml` lists the same two directories for commands typed or scripted from the repository root.
 */
class CompilerSources {
	/** `source` (a `src` directory) followed by the portable package next to it, when there is one. */
	public static function roots(source:String):Array<String> {
		var result = [source],
			library = Path.join([checkout(source), "lib", "haxeon-io"]);
		if (FileSystem.exists(library))
			result.push(library);
		return result;
	}

	/** `-cp` arguments for every root, for the pinned Haxe. */
	public static function classPath(source:String):Array<String> {
		var result = [];
		for (root in roots(source)) {
			result.push("-cp");
			result.push(root);
		}
		return result;
	}

	/** The checkout `source` (a `src` directory) belongs to. */
	public static function checkout(source:String):String
		return Path.directory(Path.removeTrailingSlashes(source));

	/**
	 * The checkout's self-hosted compiler (`bootstrap/compiler.hl`), which builds programs from these sources on the VM with no
	 * stock Haxe, or null when the checkout has none.
	 */
	public static function selfHostedCompiler(source:String):Null<String> {
		var compiler = Path.join([checkout(source), "bootstrap", "compiler.hl"]);
		return FileSystem.exists(compiler) ? compiler : null;
	}

	/** The checkout's pinned Haxe (`.tools/haxe`), which only tests and dev tools still need; it may be absent. */
	public static function pinnedHaxe(source:String):String
		return Path.join([checkout(source), ".tools", "haxe", "haxe" + (Sys.systemName() == "Windows" ? ".exe" : "")]);

	/** What builds programs from these sources: the self-hosted compiler when there is one, else the pinned Haxe. */
	public static function builder(source:String):String {
		var compiler = selfHostedCompiler(source);
		return compiler != null ? compiler : pinnedHaxe(source);
	}

	/**
	 * The arguments that make the self-hosted compiler build `mainClass` to `output`, run in the checkout, as the CMake rule
	 * for the CLI (`HAXEON_SELF_HOSTED_CLI`) and scripts/check-self-hosting.hx build their entry points. `sourcesFile` is
	 * written here: the `.hx` files of `src`, `stdlib` and `lib/haxeon-io`, relative to the checkout, in byte order.
	 */
	public static function selfHostedArguments(source:String, mainClass:String, output:String,
			sourcesFile:String):Array<String> {
		var root = checkout(source), directories = ["src", "stdlib", "lib/haxeon-io"], files = [];
		for (directory in directories)
			collect(root, directory, files);
		files.sort((left, right) -> left < right ? -1 : (left > right ? 1 : 0));
		sys.io.File.saveContent(sourcesFile, files.join("\n") + "\n");
		return [
			"--build-mode=" + build.HaxeonBuild.TOOL_BUILD_MODE,
			"--entry=" + mainClass,
			"--root=src",
			"--root=stdlib",
			"--root=lib/haxeon-io",
			"--sources-file=" + sourcesFile,
			"--output=" + output
		];
	}

	static function collect(root:String, relative:String, into:Array<String>):Void {
		var path = Path.join([root, relative]);
		if (!FileSystem.exists(path) || !FileSystem.isDirectory(path))
			return;
		for (entry in FileSystem.readDirectory(path)) {
			var child = relative + "/" + entry, full = Path.join([root, child]);
			if (FileSystem.isDirectory(full))
				collect(root, child, into);
			else if (Path.extension(entry) == "hx")
				into.push(child);
		}
	}
}
