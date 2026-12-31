package build.native;

import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import platform.UserCache;
import project.Sdk;
import std.fs.Files;
import std.process.Environment;

/**
 * Resolves the CMake executable for CMake-backed native packages and app runners: prefers `HAXEON_CMAKE`,
 * then system `cmake` on `PATH` (when >= 3.24), then a pinned copy under `<checkout|sdk>/.tools/cmake` or the
 * user cache, and lazily downloads the pinned CMake release (SHA-256 verified) when none is installed yet.
 */
class CMakeToolchain {
	public static inline final VERSION = "3.31.6";
	public static final MINIMUM_VERSION = [3, 24];

	static final versionsMutex = new std.thread.Mutex();
	static final versions = new Map<String, String>();

	/** Directory where Haxeon caches a lazily downloaded CMake installation. */
	public static function installRoot(home:String):String {
		var source = home != "" && HostFiles.exists(Paths.join([home, Sdk.MANIFEST])) ? Sdk.source(home) : null;
		if (source != null)
			return Paths.normalize(Paths.join([source, ".tools", "cmake"]));
		return Paths.normalize(Paths.join([UserCache.directory("toolchains"), 'cmake-$VERSION']));
	}

	/** Path to the cached/pinned `cmake` executable inside `installRoot(home)`. */
	public static function pinnedExecutable(home:String):String {
		var root = installRoot(home);
		if (HostSystem.isMac())
			return Paths.join([root, "CMake.app", "Contents", "bin", "cmake"]);
		return Paths.join([root, "bin", HostSystem.isWindows() ? "cmake.exe" : "cmake"]);
	}

	/**
	 * Resolves an existing runnable CMake executable (>= 3.24) without downloading:
	 * 1. `HAXEON_CMAKE` environment override
	 * 2. System `cmake` on `PATH` (if version >= 3.24)
	 * 3. Pinned `.tools/cmake` or user-cache CMake
	 */
	public static function resolveExisting(home:Null<String>):Null<String> {
		var overridePath = Environment.variable("HAXEON_CMAKE");
		if (overridePath != null && overridePath != "") {
			if (versionText(overridePath) != null)
				return overridePath;
			throw new UsageError('HAXEON_CMAKE points to "$overridePath", which could not be executed');
		}
		if (atLeast("cmake", MINIMUM_VERSION[0], MINIMUM_VERSION[1]))
			return "cmake";
		if (home != null && home != "") {
			var pinned = pinnedExecutable(home);
			if (HostFiles.exists(pinned) && atLeast(pinned, MINIMUM_VERSION[0], MINIMUM_VERSION[1]))
				return pinned;
		}
		return null;
	}

	/**
	 * Returns a runnable CMake executable (>= 3.24), preferring system `cmake` first and lazily downloading
	 * the pinned CMake release when no suitable CMake is installed.
	 */
	public static function require(home:String):String {
		var existing = resolveExisting(home);
		if (existing != null)
			return existing;
		return ensureDownloaded(home);
	}

	/** Full `cmake --version` stdout text, cached once found. */
	public static function versionText(executable:String):Null<String> {
		versionsMutex.acquire();
		var known = versions.get(executable);
		versionsMutex.release();
		if (known != null)
			return known;
		var output = HostCommand.text(executable, ["--version"]);
		if (output == null || output.isEmpty())
			return null;
		versionsMutex.acquire();
		versions.set(executable, output);
		versionsMutex.release();
		return output;
	}

	/** Parsed `[major, minor, patch]` for `executable`, or `null` when unavailable. */
	public static function versionParts(executable:String):Null<Array<Int>> {
		var output = versionText(executable);
		return output == null ? null : ToolchainCheck.parseCMakeVersion(output);
	}

	/** Whether `executable` runs and reports version >= `major.minor`. */
	public static function atLeast(executable:String, major:Int, minor:Int):Bool {
		var parsed = versionParts(executable);
		return parsed != null && (parsed[0] > major || (parsed[0] == major && parsed[1] >= minor));
	}

	/** Lazily downloads, verifies (SHA-256), and extracts the pinned CMake release into `installRoot(home)`. */
	public static function ensureDownloaded(home:String):String {
		var destination = pinnedExecutable(home),
			root = installRoot(home),
			stamp = Paths.join([root, ".haxeon-cmake-version"]);
		if (HostFiles.exists(destination) && HostFiles.exists(stamp) && HostFiles.readText(stamp).trim() == VERSION
			&& versionText(destination) != null)
			return destination;

		var asset = releaseAsset(),
			customUrl = Environment.variable("HAXEON_CMAKE_URL"),
			hasCustom = customUrl != null && customUrl != "",
			url:String = customUrl != null && customUrl != "" ? customUrl
				: 'https://github.com/Kitware/CMake/releases/download/v$VERSION/${asset.name}',
			parent = Paths.directory(root),
			archive = Paths.join([parent, '.cmake-download-$VERSION-${asset.name}']),
			stage = Paths.join([parent, '.cmake-stage-$VERSION']);
		HostFiles.createDirectory(parent);
		println('Downloading CMake $VERSION (${asset.name}) into $root');
		ToolchainInstaller.downloadVerified(url, archive, hasCustom ? null : asset.sha256);
		if (HostFiles.exists(stage))
			_ = Files.removeTree(stage);
		HostFiles.createDirectory(stage);
		ToolchainInstaller.extractArchive(archive, stage);
		if (HostFiles.exists(archive))
			HostFiles.deleteFile(archive);

		var extracted = Paths.join([stage, asset.topDir]);
		if (!HostFiles.exists(extracted)) {
			var entries = HostFiles.readDirectory(stage);
			if (entries.length == 1)
				extracted = Paths.join([stage, entries[0]]);
		}
		if (!HostFiles.exists(extracted)) {
			_ = Files.removeTree(stage);
			throw new InternalError('Extracted CMake archive did not contain an expected root directory');
		}
		if (HostFiles.exists(root))
			_ = Files.removeTree(root);
		HostFiles.rename(extracted, root);
		_ = Files.removeTree(stage);
		if (!HostSystem.isWindows() && HostFiles.exists(destination))
			_ = Files.setExecutable(destination);
		if (!HostFiles.exists(destination) || versionText(destination) == null)
			throw new UsageError('Failed to install CMake $VERSION at $destination; install cmake >= 3.24 on PATH or set HAXEON_CMAKE');
		HostFiles.writeText(stamp, VERSION + "\n");
		return destination;
	}

	/** Release asset metadata for the current host OS and architecture (official Kitware v3.31.6 SHA-256 manifest). */
	public static function releaseAsset():{name:String, topDir:String, sha256:String} {
		if (HostSystem.isWindows()) {
			var arch = (Environment.variable("PROCESSOR_ARCHITECTURE") ?? "").toLowerCase();
			if (arch.contains("arm")) {
				var top = 'cmake-$VERSION-windows-arm64';
				return {
					name: '$top.zip',
					topDir: top,
					sha256: "fa648fd417f44e6cb08928964a480ade0d18df421f9b623639dba22f9b301e4e"
				};
			}
			var top = 'cmake-$VERSION-windows-x86_64';
			return {
				name: '$top.zip',
				topDir: top,
				sha256: "d163cd3ab4959b0a53fa8988f2ddbd2e6c501658201e6a154386bad9dbe4f836"
			};
		}
		if (HostSystem.isMac()) {
			var top = 'cmake-$VERSION-macos-universal';
			return {
				name: '$top.tar.gz',
				topDir: top,
				sha256: "330b9514f5112e5ed4fb08b8b05803b776fd9b539a6ae12927d14dcc0ee2ba8d"
			};
		}
		var machine = (HostCommand.text("uname", ["-m"]) ?? "x86_64").toLowerCase();
		if (machine == "aarch64" || machine == "arm64") {
			var top = 'cmake-$VERSION-linux-aarch64';
			return {
				name: '$top.tar.gz',
				topDir: top,
				sha256: "b4cc788d63112b2749b40627e719eb5d3b8ed8f00c36d77189f4019cfe64bc9e"
			};
		}
		var top = 'cmake-$VERSION-linux-x86_64';
		return {
			name: '$top.tar.gz',
			topDir: top,
			sha256: "5a1133ff103c71eb5120e2cc3de922733e7d8a26a98ae716397e8676adb367bf"
		};
	}
}
