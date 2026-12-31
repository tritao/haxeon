package cli.dev;

import build.AotCompiler;
import build.HashLinkPath;
import cli.live.LiveHostBuild;
import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import project.PackageManifest;
import project.PackageResolver;
import project.Sdk;
import project.sources.RegistryIndex;
import project.sources.RegistryPublisher;
import project.sources.RegistrySourceAcquirer;
import project.sources.SourceCache;
import std.fs.Files;
import std.process.Environment;
import std.regex.Regex;

/** Parsed options for `haxeon dev package`. */
typedef ReleasePackageOptions = {
	final output:String;
	final version:String;
	final archive:Bool;
	final stdlibCache:Bool;
}

/**
 * `haxeon dev package [--output=DIR] [--version=VERSION] [--no-archive] [--no-stdlib-cache]`: stages this checkout's release
 * for the platform it runs on, `DIR/haxeon-VERSION-PLATFORM/` (`DIR` is `out/release` by default), and archives it beside, as
 * `.tar.gz` or, on Windows, `.zip` (docs/DEVELOPMENT.md, Releases). The release is Haxeon's SDK (docs/design/SDK_LAYOUT.md),
 * made in three steps:
 *
 * - the install: a copy of the checkout's out/sdk as its native build staged it (CMakeLists.txt, `haxeon-sdk`), which is the one
 *   definition of the layout, without what a release has of its own (its manifest, registry, and stdlib unit cache) and without the
 *   leftovers of publishing by rename;
 * - the named roots materialized: the standard library, the templates, and the registry, each first-party package published from
 *   the checkout's at its version (`publishRegistry`), at the relative roots the release's manifest names;
 * - what only a release has: the programs a checkout builds from the compiler's sources when a command needs them, prebuilt and
 *   stamped with the sources' digest (`AotCompiler.shipped`: the compiler's bytecode, built by the checked-in one as the CLI builds the
 *   compiler in a checkout, and both flavors of the live development host, `LiveHostBuild`), a pre-warmed read-only stdlib unit
 *   cache (`unit-cache/`, via `StdlibStoreBuild`, unless `--no-stdlib-cache`), LICENSE, NOTICE and README.md, and the
 *   manifest, which records that digest and names no `source`, which makes the directory a release (`project.Sdk`).
 *
 * The CLI built ahead of time (`bin/haxeon-cli-aot`, CMakeLists.txt) is in the install when the native build made it, and the
 * launcher runs it while it is no older than the CLI's bytecode: a stale one is an error, and the release's copy is dated after
 * the bytecode's.
 *
 * The compiler built ahead of time is in the install when `haxeon dev aot` built it from these sources; a stale one is an error,
 * as the release would never run it. The compiler's sources stay behind: every stamp must hold the digest the manifest records.
 */
class ReleasePackage {
	/** Files that publishing by rename leaves beside a program a process still ran (cmake/haxeon-replace.cmake, haxeon-publish.cmake). */
	static final PUBLISHING_LEFTOVER = Regex.compile("\\.(new|old|replaced)-[0-9a-z]+$").unwrap();

	/**
	 * The longest path a release may hold, its own directory's name included. Windows limits a path's length (MAX_PATH), and
	 * the directory a release is unpacked in takes the rest.
	 */
	static final LONGEST_PATH = 170;

	static inline final CLI_AOT = "haxeon-cli-aot";
	static inline final CLI_BYTECODE = "haxeon-cli.hl";

	/** The jobs the live hosts' builds run, as a build's default. */
	static inline final BUILD_JOBS = 4;

	public static function parseArguments(arguments:Array<String>, home:String):ReleasePackageOptions {
		home = Paths.normalize(home);
		var output = Paths.join([home, "out", "release"]),
			version = project.PackageCompatibility.CURRENT_HAXEON,
			archive = true,
			stdlibCache = true;
		for (argument in arguments)
			if (argument.startsWith("--output="))
				output = absolute(argument.removePrefix("--output="));
			else if (argument.startsWith("--version="))
				version = argument.removePrefix("--version=");
			else if (argument == "--no-archive")
				archive = false;
			else if (argument == "--no-stdlib-cache")
				stdlibCache = false;
			else
				throw new InternalError('Usage: haxeon dev package [--output=DIR] [--version=VERSION] [--no-archive] [--no-stdlib-cache] (unexpected "$argument")');
		if (version == "" || Regex.compile("[/\\\\\\s]").unwrap().isMatch(version))
			throw new InternalError('Not a release version: "$version"');
		return {
			output: output,
			version: version,
			archive: archive,
			stdlibCache: stdlibCache
		};
	}

	/** Whether a top-level entry of the checkout's `out/sdk` should be copied into a staged release. */
	public static function shouldCopySdkEntry(entry:String):Bool
		return entry != Sdk.MANIFEST && entry != "registry" && entry != "build-cache" && entry != "unit-cache"
			&& entry != "queries";

	/** Arguments passed to `StdlibStoreBuild.run` to pre-warm `<releaseRoot>/unit-cache`. */
	public static function stdlibCacheArguments(releaseRoot:String):Array<String>
		return ["--output=" + Sdk.unitCache(releaseRoot), "--all-targets", "--build-mode=all"];

	public static function run(arguments:Array<String>, home:String):Int {
		home = Paths.normalize(home);
		var options = parseArguments(arguments, home),
			output = options.output,
			version = options.version,
			archive = options.archive;

		var sdk = Sdk.ofCheckout(home),
			compilerSource = AotCompiler.sources(sdk),
			native = AotCompiler.executable(sdk);
		if (compilerSource == null)
			throw new InternalError('No compiler sources for SDK at $sdk');
		var digest = AotCompiler.sourcesDigest(sdk, compilerSource);
		if (!HostFiles.exists(HashLinkPath.executable(sdk))
			|| !HostFiles.exists(HashLinkPath.executable(sdk, "haxeon")))
			throw new InternalError('Missing ${HashLinkPath.executable(sdk, "haxeon")}: build the native runtime first (haxeon dev native)');
		if (HostFiles.exists(native) && AotCompiler.current(sdk) == null)
			throw new InternalError('$native is stale: rebuild it with "haxeon dev aot", or remove it to package without it');
		var cliAot = HashLinkPath.executable(sdk, CLI_AOT);
		if (HostFiles.exists(cliAot) && isOlder(cliAot, Paths.join([HashLinkPath.directory(sdk), CLI_BYTECODE])))
			throw new InternalError('$cliAot is stale: rebuild it with "haxeon dev native", or remove it to package without it');
		var shipped = [
			{
				name: AotCompiler.BYTECODE,
				path: new ToolArtifacts(home).resolve({main: "cli.CompilerExecutable", classPaths: [], defines: []})
			}
		];
		for (instrument in [false, true])
			shipped.push({name: LiveHostBuild.name(instrument),
				path: LiveHostBuild.build(sdk, BUILD_JOBS, instrument)});

		var name = 'haxeon-$version-${platform()}', root = Paths.join([output, name]);
		removeTreeIfExists(root);
		HostFiles.createDirectory(root);
		// Include the staged platform payloads with the host SDK files.
		for (entry in HostFiles.readDirectory(sdk))
			if (shouldCopySdkEntry(entry)) {
				var sourcePath = Paths.join([sdk, entry]),
					targetPath = Paths.join([root, entry]);
				if (HostFiles.isDirectory(sourcePath))
					copyTree(sourcePath, targetPath);
				else
					copyFile(sourcePath, targetPath);
			}
		var bin = Paths.join([root, Paths.withoutDirectory(HashLinkPath.directory(sdk))]);
		var shaderCompiler = build.shader.ShaderBuild.pinnedCompiler(sdk);
		copyFile(shaderCompiler, Paths.join([bin, Paths.withoutDirectory(HashLinkPath.executable(sdk, "sokol-shdc"))]));

		copyFile(Paths.join([home, "vendor", "nativekit", "LICENSE"]), Paths.join([root, "LICENSE-nkgpu-shaders.txt"]));
		for (entry in HostFiles.readDirectory(bin))
			if (PUBLISHING_LEFTOVER.isMatch(entry))
				HostFiles.deleteFile(Paths.join([bin, entry]));
		// The launcher compares their times, which a copy need not keep.
		if (HostFiles.exists(cliAot))
			copyFile(cliAot, Paths.join([bin, Paths.withoutDirectory(cliAot)]));
		// The roots the checkout's SDK names, materialized in the release.
		copyTree(Sdk.stdlib(sdk), Paths.join([root, "stdlib"]));
		copyTree(Sdk.templates(sdk), Paths.join([root, "templates"]));
		publishRegistry(sdk, Paths.join([root, "registry"]));
		// What only a release has; the manifest is written last.
		for (program in shipped) {
			// A new file, not one with the build's own mode: a compiler's output is private to its user.
			HostFiles.copy(program.path, Paths.join([bin, program.name]));
			HostFiles.writeText(AotCompiler.stampOf(Paths.join([bin, program.name])), digest + "\n");
		}
		if (options.stdlibCache) {
			var cacheStatus = StdlibStoreBuild.run(stdlibCacheArguments(root), home);
			if (cacheStatus != 0)
				throw new InternalError('Failed to build stdlib unit cache for release (exit $cacheStatus)');
		}
		// The stamps hold the digest of what the release holds: no source changed while it was made.
		if (AotCompiler.sourcesDigest(sdk, compilerSource) != digest)
			throw new InternalError("The compiler sources changed while the release was made; run it again");
		for (file in ["LICENSE", "NOTICE", "README.md"])
			if (HostFiles.exists(Paths.join([home, file])))
				copyFile(Paths.join([home, file]), Paths.join([root, file]));
		requireShortPaths(output, name);
		var commit = ProcessRunner.capture("git", ["-C", home, "rev-parse", "--short=12", "HEAD"]);
		HostFiles.writeText(Paths.join([root, Sdk.MANIFEST]),
			Sdk.releaseManifest(version, commit.status == 0 ? commit.output.trim() : "unknown",
			platform(), digest));
		println('Staged $root' + (HostFiles.exists(native)
			? "" : ' (without $native: run "haxeon dev aot" first to include it)'));
		if (!archive)
			return 0;
		var file = name + (HostSystem.isWindows() ? ".zip" : ".tar.gz");
		if (HostFiles.exists(Paths.join([output, file])))
			HostFiles.deleteFile(Paths.join([output, file]));
		var status = archiveRelease(output, name, file);
		if (status != 0)
			return status;
		println('Archived ${Paths.join([output, file])}');
		return 0;
	}

	/** Fails on the paths below `name` in `output` longer than a release may hold, so Windows can unpack and read it. */
	static function requireShortPaths(output:String, name:String):Void {
		var long:Array<String> = [];
		function walk(relative:String):Void
			for (entry in HostFiles.readDirectory(Paths.join([output, relative]))) {
				var path = relative + "/" + entry;
				if (HostFiles.isDirectory(Paths.join([output, path])))
					walk(path);
				else if (path.codePointCount() > LONGEST_PATH)
					long.push(path);
			}
		walk(name);
		if (long.length > 0)
			throw new InternalError('These release paths are longer than $LONGEST_PATH characters, which Windows may not reach '
				+ 'once unpacked; leave them out with their package\'s publish.exclude, or shorten them:\n  '
				+ long.join("\n  "));
	}

	/**
	 * The release's haxeon registry: each package of the checkout's (out/sdk/registry, which resolves them live) published at its
	 * version, its path dependencies on the others as version ranges. Each is then resolved from the release's registry alone,
	 * which checks that what was published is a whole package graph.
	 */
	static function publishRegistry(home:String, registry:String):Void {
		var checkout = Sdk.registryRoot(home), index = checkout == null ? null : RegistryIndex.load(checkout);
		if (index == null)
			throw new InternalError('This checkout has no haxeon registry at $checkout: build it with scripts/build-native.sh');
		var packages = index.liveDirectories(), names = [for (name in index.packages.keys()) name];
		std.Comparison.sort(names);
		var published:Array<String> = [];
		for (name in names) {
			var live = index.live(name);
			if (live == null)
				throw new InternalError('The checkout\'s haxeon registry has "$name" without a package directory');
			var livePath = live.path;
			if (livePath == null)
				throw new InternalError('The checkout\'s haxeon registry has "$name" without a package directory');
			var manifest = PackageManifest.find(livePath);
			if (manifest == null)
				throw new InternalError('The checkout\'s haxeon registry has "$name" without a package directory');
			RegistryPublisher.publish(manifest, registry, name, live.version, packages);
			published.push(Paths.join([registry, name, live.version, Paths.withoutDirectory(manifest)]));
		}
		var resolver = new PackageResolver(new RegistrySourceAcquirer(SourceCache.registryRoot(), registry));
		for (manifest in published)
			resolver.resolve(manifest);
		println('Published ${names.length} packages into the release\'s haxeon registry: ${names.join(", ")}');
	}

	/** The release's platform name: the operating system and the processor, as `linux-x86_64` or `windows-arm64`. */
	public static function platform():String {
		var system = switch HostSystem.systemName() {
			case "Windows": "windows";
			case "Mac": "macos";
			case _: "linux";
		};
		var machine = HostSystem.isWindows()
			? Environment.variable("PROCESSOR_ARCHITECTURE") : ProcessRunner.capture("uname",
			["-m"]).output.trim();
		var processor = switch machine == null ? "" : machine.toLowerCase() {
			case "amd64", "x86_64", "x64": "x86_64";
			case "arm64", "aarch64": "arm64";
			case other: throw new InternalError('Unknown processor "$other"');
		};
		return '$system-$processor';
	}

	/** Whether `file` was last written before `other` was; false when either cannot be asked. */
	static function isOlder(file:String, other:String):Bool
		return switch [Files.metadata(file), Files.metadata(other)] {
			case [Ok(built), Ok(source)]: built.modified < source.modified;
			case _: false;
		}

	static function absolute(path:String):String
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([Files.workingDirectory().toString(), path]));

	static function copyTree(from:String, to:String):Void {
		switch Files.copyTree(from, to) {
			case Ok():
			case Err(error):
				throw new InternalError('Could not copy $from to $to: ${error.describe()}');
		}
	}

	static function copyFile(from:String, to:String):Void {
		HostFiles.createDirectory(Paths.directory(to));
		HostFiles.copy(from, to);
	}

	static function removeTreeIfExists(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		switch Files.removeTree(path) {
			case Ok():
			case Err(error):
				throw new InternalError('Could not remove $path: ${error.describe()}');
		}
	}

	static function archiveRelease(output:String, name:String, file:String):Int {
		if (HostSystem.isWindows()) {
			var status = ProcessRunner.run("tar", ["-a", "-cf", file, name], output, new Map());
			if (status == 0)
				return 0;
			return ProcessRunner.run("powershell", [
				"-NoProfile",
				"-Command",
				'Compress-Archive -Force -Path "$name" -DestinationPath "$file"'
			], output, new Map());
		}
		return ProcessRunner.run("tar", ["-czf", file, name], output, new Map());
	}
}
