package build;

import build.execution.ContentDigestCache;
import haxe.io.Path;
import sys.FileSystem;

/**
 * Where the compiler's own sources are, and how a program is built from them: the `src` directory and the portable package beside
 * it (`lib/portable`). Every place that builds or fingerprints the compiler asks here, so the class path is written once.
 * `common.hxml` lists the same two directories for commands typed or scripted from the repository root.
 */
class CompilerSources {
	/** `source` (a `src` directory) followed by the portable package next to it, when there is one. */
	public static function roots(source:String):Array<String> {
		var result = [source],
			library = Path.join([checkout(source), "lib", "portable"]);
		if (FileSystem.exists(library))
			result.push(library);
		return result;
	}

	/**
	 * The packages of the checkout the command line and the language server use, by the package their modules are in: HXON's
	 * parser, which `haxeon fmt` and the server format `.hxon` files with, and its schemas. They are Haxeon code, so stock Haxe
	 * does not see them, and no module of `src/compiler` or `src/build`, which it still types, may import one. CMakeLists.txt and
	 * cmake/haxeon-compiler-server.cmake list the same ones (HAXEON_COMPILER_PACKAGES).
	 */
	public static final PACKAGES:Array<{name:String, path:String}> = [
		{name: "std.document", path: "packages/document/src"},
		{name: "std.expression", path: "packages/expression/src"},
		{name: "std.schema", path: "packages/schema/src"}
	];

	/** The source directories of `PACKAGES` in the checkout `source` belongs to, those that exist. */
	public static function packageRoots(source:String):Array<String>
		return [for (entry in PACKAGES) {
			var path = Path.join([checkout(source), entry.path]);
			if (FileSystem.exists(path))
				path;
		}];

	/**
	 * The arguments that let a program built from these sources import `PACKAGES`: each one's root, under its package's name, and
	 * that its closures escape by default, as its manifest leaves them. The paths are below `directory`, or relative to the
	 * checkout the compiler runs in without one.
	 */
	public static function packageArguments(?directory:String):Array<String> {
		var arguments = [];
		for (entry in PACKAGES) {
			var path = directory == null ? entry.path : Path.join([directory, entry.path]);
			arguments.push('--package-root=${entry.name}=$path');
			arguments.push('--escaping-closures=$path');
		}
		return arguments;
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

	/** The compiler worker's entry point (`CompilerClient` builds it to bytecode when nothing prebuilt is current). */
	public static inline final WORKER_MAIN = "cli.CompilerServer";

	/** The build mode of every tool built from these sources (`cli.dev.ToolArtifacts.BUILD_MODE` says why). */
	public static inline final TOOL_BUILD_MODE = "release";

	/** The worker's bytecode the native build compiles beside the VM (HAXEON_PREBUILT_WORKER in CMakeLists.txt). */
	public static inline final PREBUILT_WORKER = "haxeon-compiler-server.hl";

	/**
	 * The worker's bytecode the native build compiled beside the VM of SDK `home` (`PREBUILT_WORKER`), when it is what building
	 * it here would make: its stamp (`PREBUILT_WORKER.sources`, written by cmake/haxeon-compiler-server.cmake) names the digest
	 * of these sources and the standard library (`AotCompiler.sourcesDigest`) and of the self-hosted compiler that built it, and
	 * both still match. Else null, and the worker is built from the sources.
	 */
	public static function prebuiltWorker(home:String, source:String, ?digests:ContentDigestCache):Null<String> {
		var program = Path.join([HashLinkPath.directory(home), PREBUILT_WORKER]), stamp = program + ".sources";
		try {
			if (!FileSystem.exists(program) || !FileSystem.exists(stamp))
				return null;
			var expected = workerStamp(home, source, digests);
			return expected != null && sys.io.File.getContent(stamp) == expected ? program : null;
		} catch (_:haxe.Exception) {
			return null;
		}
	}

	/**
	 * The stamp a prebuilt worker built now from these sources would have (`prebuiltWorker`), or null when the checkout has no
	 * self-hosted compiler to build it: the sources' digest, the compiler's and the compile arguments (`selfHostedFlags`), so that
	 * a change to any of them is a stale stamp. cmake/haxeon-compiler-server.cmake writes the same text.
	 */
	public static function workerStamp(home:String, source:String, ?digests:ContentDigestCache):Null<String> {
		var compiler = selfHostedCompiler(source);
		if (compiler == null)
			return null;
		if (digests == null)
			digests = new ContentDigestCache();
		return 'sources ${AotCompiler.sourcesDigest(home, source, digests)}\nbuilder ${digests.file(compiler)}\n'
			+ 'arguments ${selfHostedFlags(WORKER_MAIN, source).join(" ")}\n';
	}

	/**
	 * What every program built from the sources at `source` is, whichever its entry: the digest of those sources and of what builds
	 * them. A build's worker and the compiler that runs once are two programs of one compiler, and each reads the units the other
	 * saved (`compiler.modules.CodeIdentityTable.compilerVersion`).
	 */
	public static function identity(home:String, source:String, ?digests:ContentDigestCache):String {
		if (digests == null)
			digests = new ContentDigestCache();
		return compiler.core.TextDigest
			.sha256('sources ${AotCompiler.sourcesDigest(home, source, digests)}\nbuilder ${digests.file(builder(source))}\n');
	}

	/** What builds programs from these sources: the self-hosted compiler when there is one, else the pinned Haxe. */
	public static function builder(source:String):String {
		var compiler = selfHostedCompiler(source);
		return compiler != null ? compiler : pinnedHaxe(source);
	}

	/**
	 * The arguments that make the self-hosted compiler build `mainClass` to `output`, run in the checkout, as
	 * scripts/check-self-hosting.hx builds its entry points. `sourcesFile` is
	 * written here: the `.hx` files of `src`, `stdlib` and `lib/portable`, relative to the checkout, in byte order.
	 */
	public static function selfHostedArguments(source:String, mainClass:String, output:String,
			sourcesFile:String):Array<String> {
		var root = checkout(source), directories = ["src", "stdlib"], files = [];
		if (FileSystem.exists(Path.join([root, "lib", "portable"])))
			directories.push("lib/portable");
		for (directory in directories)
			collect(root, directory, files);
		files.sort((left, right) -> left < right ? -1 : (left > right ? 1 : 0));
		sys.io.File.saveContent(sourcesFile, files.join("\n") + "\n");
		return selfHostedFlags(mainClass, source).concat(["--sources-file=" + sourcesFile, "--output=" + output]);
	}

	/**
	 * The arguments of `selfHostedArguments` before the sources list and the output, which name no file. For the worker
	 * (`WORKER_MAIN`) they are part of its stamp (`workerStamp`); CMakeLists.txt builds the prebuilt worker with the same
	 * (HAXEON_WORKER_ARGUMENTS in cmake/haxeon-compiler-server.cmake).
	 */
	public static function selfHostedFlags(mainClass:String, ?source:String):Array<String> {
		var flags = [
			"--build-mode=" + TOOL_BUILD_MODE,
			"--compat=haxe",
			"--entry=" + mainClass,
			"--root=src",
			"--root=stdlib"
		];
		if (source == null || FileSystem.exists(Path.join([checkout(source), "stdlib", "compat"])))
			flags.push("--root=stdlib/compat");
		if (source == null || FileSystem.exists(Path.join([checkout(source), "lib", "portable"])))
			flags.push("--root=lib/portable");
		return flags;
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
