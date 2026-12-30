package build.native;

import build.BuildEnvironment;
import compiler.core.Paths;
import compiler.core.TextDigest;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.TargetLayout;
import platform.UserCache;
import project.ResolvedPackage;
import project.Sdk;
import runtime.SystemRandom;
import std.process.Environment;
import std.regex.Regex;

/**
 * Where CMake packages build when a project build shares them. Every project that uses a native package reaches the
 * same tree, so an application and the test projects that depend on it configure and compile the package once.
 *
 * A tree is named by what decides its contents: the package, the real path of the CMake source directory (so
 * checkouts and worktrees that hold different sources never share, and ones that reach the same source through
 * junctions or symbolic links do), the CMake target, the build target and the profile. A different toolchain or
 * generator is a different `cmake*` directory inside it. CMake and Ninja rebuild what a source change touched, so
 * sharing a tree never serves stale code. Each configure, build and publish step of a tree runs under its cross-process lock (`cmake/haxeon-locked.cmake`).
 *
 * Packages publish their runtime libraries into the project's own `host/native/<package>` directory afterwards, so
 * everything that loads libraries from a project's build directory keeps working.
 */
class NativeCache {
	/** The oldest CMake the scripts that build shared trees take (`cmake/haxeon-locked.cmake`), as for all of Haxeon's CMake. */
	static final minimumCMake = [3, 24];

	static var cmakeUsable:Null<Bool> = null;

	/** The version `cmake --version` reports (CMake's `CMAKE_VERSION`), once `cmakeAtLeast` asked. */
	static var cmakeVersion:Null<String> = null;

	/**
	 * What a tree configured from the probe's initial cache is set up with beyond the cache entries themselves, which enter the
	 * key as they are: raise it when that changes (how the cache and the seed are applied), so existing trees, which keep
	 * the initial cache of their first configure, are replaced instead of silently keeping the old settings.
	 */
	static final initialCacheLayout = 1;

	static var scriptHome:Null<String> = null;
	static final realPaths = new Map<String, String>();

	/**
	 * The cache directory, or null when projects build their own trees: `out/native-cache` of the checkout of the SDK at `home`,
	 * or for a release, whose install directory is not written, `native` in the user's cache. `HAXEON_NATIVE_CACHE` names another
	 * directory, `off` disables the cache. The instrumented flavor keeps its own trees, which publish debug databases as well.
	 */
	public static function root(home:String, environment:BuildEnvironment):Null<String> {
		var configured = Environment.variable("HAXEON_NATIVE_CACHE");
		if (environment.instrument != null || configured == "off" || configured == "0" || !cmakeAtLeast())
			return null;
		scriptHome = home;
		var source = Sdk.source(home);
		return canonical(configured != null && configured != "" ? configured : source != null ? Paths.join([
			source,
			"out",
			"native-cache"
		]) : UserCache.directory("native"));
	}

	/**
	 * One spelling for a path: real (junctions and links followed), forward slashes, and on Windows a lower-case drive
	 * letter. Callers that reach the same directory by different routes, such as a shell and a script, get the same
	 * answer, so keys and CMake arguments stay the same and nothing rebuilds.
	 */
	public static function canonical(path:String):String {
		var exists = HostFiles.exists(path), normalized = Paths.normalize(exists ? HostFiles.fullPath(path) : path);
		var known = realPaths.get(normalized);
		if (known != null)
			return known;
		var real = normalized;
		var home = scriptHome;
		if (exists && home != null) {
			var output = HostCommand.text("cmake", [
				"-DP=" + normalized,
				"-P",
				Paths.join([Sdk.cmakeDirectory(home), "haxeon-real-path.cmake"])
			]);
			if (output != null && output != "")
				real = Paths.normalize(output);
		}
		return remember(normalized, real);
	}

	/**
	 * Finds the real paths of `paths` with one CMake process, so the `canonical` calls that follow answer from memory: each
	 * process takes some 50 ms on Windows, and lowering a project asks for its home and every CMake package's source. Paths that
	 * are known already, missing, or contain a `;` or `|` are left to `canonical`.
	 */
	public static function resolveAll(paths:Array<String>):Void {
		var home = scriptHome;
		if (home == null)
			return;
		var pending:Array<String> = [], seen = new Map<String, Bool>();
		for (path in paths) {
			if (path == null || !HostFiles.exists(path))
				continue;
			var normalized = Paths.normalize(HostFiles.fullPath(path));
			if (realPaths.exists(normalized) || seen.exists(normalized) || normalized.contains(";")
				|| normalized.contains("|"))
				continue;
			seen.set(normalized, true);
			pending.push(normalized);
		}
		if (pending.length < 2)
			return;
		var output = HostCommand.text("cmake", [
			"-DPATHS=" + pending.join(";"),
			"-P",
			Paths.join([Sdk.cmakeDirectory(home), "haxeon-real-path.cmake"])
		]);
		if (output == null)
			return;
		var reals = output.split("|");
		// An older script prints one path for P only: then each path is resolved on its own, as before.
		if (reals.length != pending.length)
			return;
		for (index in 0...pending.length)
			if (reals[index].trim() != "")
				remember(pending[index], Paths.normalize(reals[index].trim()));
	}

	static function remember(normalized:String, real:String):String {
		if (HostSystem.isWindows() && real.byteLength() > 1 && real.utf8Bytes().get(1) == ":".code) {
			var second = real.utf8Bytes().textIndex(1);
			real = real.slice(real.startIndex(), second).toLowerCase() + real.slice(second);
		}
		realPaths.set(normalized, real);
		// A real path is its own real path, so canonical(canonical(path)) needs no second probe.
		realPaths.set(real, real);
		return real;
	}

	static final toolchainEnvVars = [
		"CC",
		"CXX",
		// Another choice of compilers than CMake's own (`ZigToolchain`), and where they are.
		"HAXEON_TOOLCHAIN",
		"HAXEON_ZIG_HOME",
		"VCToolsVersion",
		"VisualStudioVersion",
		"WindowsSDKVersion",
		"VSCMD_ARG_TGT_ARCH",
		"INCLUDE",
		"LIB",
		// CMake takes the first configure's compile and link flags, and the macOS SDK and deployment target, from these.
		"CFLAGS",
		"CXXFLAGS",
		"CPPFLAGS",
		"LDFLAGS",
		"SDKROOT",
		"MACOSX_DEPLOYMENT_TARGET"
	];

	/** The toolchain variables as `NAME=value`, which name the trees and probes they configure. */
	static function toolchainEnvironment():Array<String>
		return [
			for (name in toolchainEnvVars)
				name + "=" + '${ProcessRunner.environmentValue(name)}'
		];

	/**
	 * Where the native toolchain is detected once for every shared tree of a build target (see `toolchainProbe` in
	 * `cmake/haxeon-locked.cmake`), named by what decides the detection: the target, the toolchain's cache entries, the
	 * Ninja and the MSVC environment. `entries` are `NAME=value` settings, which the probe and the trees get from `initialCache`.
	 */
	public static function toolchainProbe(root:String, layout:TargetLayout, environment:BuildEnvironment,
			entries:Array<String>, ninja:String):{
				key:String,
				root:String,
				source:String,
				build:String,
				initialCache:String,
				marker:String
			} {
		var identity = [environment.target.toString(), ninja].concat(entries).concat(toolchainEnvironment()).join("\n");
		if (HostSystem.isWindows() || HostSystem.isMac())
			identity = identity.toLowerCase();
		var digest = TextDigest.sha256(identity),
			key = digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(10)),
			directory = Paths.join([root, layout.targetDirectory(), "toolchain-" + key]),
			marker = Paths.join([directory, "probed"]);
		forgetUnusableProbe(marker, directory + ".lock");
		return {
			key: key,
			root: directory,
			source: Paths.join([directory, "source"]),
			build: Paths.join([directory, "build"]),
			initialCache: Paths.join([directory, "initial-cache.cmake"]),
			marker: marker
		};
	}

	/**
	 * Deletes the probe's mark (its declared output) when it records a failed probe or one that another CMake version ran
	 * ("<status> <version>", see `haxeon-locked.cmake`), so the probe action runs again: otherwise one bad moment (a virus
	 * scanner holding a file, an incomplete developer environment) would leave every later tree detecting for itself, and a
	 * CMake upgrade would leave the trees without a seed, with nothing reporting why.
	 *
	 * Fast-paths without spawning anything when the mark is absent or already usable. When an unusable mark is found, it
	 * removes it under the probe's own lock (`lockPath`) via `haxeon-locked.cmake -DFORGET_PROBE=...` so concurrent
	 * configures and probes never observe a mid-read rename or race with a probe writing a fresh mark.
	 */
	static function forgetUnusableProbe(marker:String, lockPath:String):Void {
		if (!HostFiles.exists(marker))
			return;
		var expected = cmakeVersion == null ? null : "0 " + cmakeVersion;
		function usable(path:String):Bool {
			var recorded = HostFiles.readText(path).trim();
			return recorded == expected || (expected == null && recorded.startsWith("0 "));
		}
		try {
			if (usable(marker))
				return;
		} catch (_:Exception) {
			return;
		}
		var home = scriptHome;
		if (home != null) {
			var ran = HostCommand.text("cmake", [
				"-DLOCK=" + lockPath,
				"-DPROBE_MARK=" + marker,
				"-DFORGET_PROBE=" + (cmakeVersion == null ? "" : cmakeVersion),
				"-P",
				Paths.join([Sdk.cmakeDirectory(home), "haxeon-locked.cmake"])
			]);
			if (ran != null)
				return;
		}
		var aside = marker + ".unusable-" + SystemRandom.next(0x7fffffff);
		try {
			HostFiles.rename(marker, aside);
			if (usable(aside) && !HostFiles.exists(marker))
				HostFiles.rename(aside, marker);
		} catch (_:Exception) {}
		try {
			if (HostFiles.exists(aside))
				HostFiles.deleteFile(aside);
		} catch (_:Exception) {}
	}

	/**
	 * The tree of a package's CMake project: `cmake*` holds the build and `out` the libraries it produces. `dependencies` are
	 * the trees of the packages it builds on, which its configure finds (`CMAKE_PREFIX_PATH`).
	 */
	public static function treeRoot(root:String, layout:TargetLayout, environment:BuildEnvironment,
			resolvedPackage:ResolvedPackage, source:String,
			target:String, dependencies:Array<String>, ?initialCache:Array<String>, ?ccache:String):String {
		// What decides a tree's configuration: the source, the target and profile, the SDK (CMAKE_PROJECT_INCLUDE and the pinned
		// tools come from it), the compilers/environment/ccache and the trees it builds on. The configure arguments are the same
		// for every project that reaches a package (NativeKit modules are chosen by the packages' own CMakeLists, not by
		// arguments), so nothing else of a project belongs here. A tree configured from the toolchain probe's initial cache
		// (`initialCache`, its `NAME=value` entries) keeps the values of its first configure, so those and `initialCacheLayout`
		// are part of it too.
		var fullSource = canonical(source),
			home = scriptHome == null ? "" : canonical(scriptHome),
			compilers = toolchainEnvironment().concat(["ccache=" + '$ccache']).join(",");
		var identity = [
			fullSource,
			target,
			environment.target.toString(),
			'${environment.profile}',
			home,
			compilers
		].concat(dependencies)
			.concat(initialCache == null ? [] : ['initial cache, layout $initialCacheLayout'].concat(initialCache))
			.join("\n");
		// Case-insensitive file systems (Windows, macOS) reach one directory by several spellings.
		if (HostSystem.isWindows() || HostSystem.isMac())
			identity = identity.toLowerCase();
		var digest = TextDigest.sha256(identity),
			key = digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(10)),
			name = Regex.compile("[^A-Za-z0-9_.]+").unwrap().replace(resolvedPackage.name, "-");
		return Paths.join([root, layout.targetDirectory(), name + "-" + key]);
	}

	static function cmakeAtLeast():Bool {
		if (cmakeUsable == null) {
			// One `cmake --version` for both: the parsed version, and the full text as CMake's CMAKE_VERSION has it (a release
			// candidate's suffix included), which the probe's mark records.
			var output = HostCommand.text("cmake", ["--version"]),
				version = output == null ? null : ToolchainCheck.parseCMakeVersion(output),
				full = Regex.compile("version ([0-9][^ \\t\\r\\n]*)").unwrap();
			cmakeUsable = version != null
				&& (version[0] > minimumCMake[0] || (version[0] == minimumCMake[0] && version[1] >= minimumCMake[1]));
			var reported = version != null && output != null ? full.find(output) : null;
			if (reported != null)
				cmakeVersion = reported.group(1) ?? "";
		}
		return cmakeUsable ?? false;
	}
}
