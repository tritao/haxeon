package build.native;

import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import std.process.Environment;

/**
 * Resolves the CMake executable for CMake-backed native packages and app runners: prefers `HAXEON_CMAKE`,
 * then system `cmake` on `PATH` (when >= 3.24), then a pinned copy under `<checkout|sdk>/.tools/cmake` or the
 * user cache, and lazily downloads the pinned CMake release (SHA-256 verified) when none is installed yet.
 */
class CMakeToolchain {
	public static inline final VERSION = "3.31.6";
	public static final MINIMUM_VERSION = [3, 24];

	/** Directory where Haxeon caches a lazily downloaded CMake installation. */
	public static function installRoot(home:String):String
		return PinnedTool.installRoot(home, "cmake", VERSION);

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
	public static function resolveExisting(home:Null<String>):Null<String>
		return PinnedTool.resolveExisting("HAXEON_CMAKE", "cmake",
			() -> home != null && home != "" ? pinnedExecutable(home) : null,
			executable -> atLeast(executable, MINIMUM_VERSION[0], MINIMUM_VERSION[1]));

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
	public static function versionText(executable:String):Null<String>
		return PinnedTool.versionText(executable);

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

		var asset = releaseAsset();
		PinnedTool.install({
			label: 'CMake $VERSION (${asset.name})',
			urlVariable: "HAXEON_CMAKE_URL",
			url: 'https://github.com/Kitware/CMake/releases/download/v$VERSION/${asset.name}',
			sha256: asset.sha256,
			archive: Paths.join([Paths.directory(root), '.cmake-download-$VERSION-${asset.name}']),
			root: root,
			topDir: asset.topDir
		});
		PinnedTool.markExecutable(destination);
		if (!HostFiles.exists(destination) || versionText(destination) == null)
			throw new UsageError('Failed to install CMake $VERSION at $destination; install cmake >= 3.24 on PATH or set HAXEON_CMAKE');
		HostFiles.writeText(stamp, VERSION + "\n");
		return destination;
	}

	/** Release asset metadata for the current host OS and architecture (official Kitware v3.31.6 SHA-256 manifest). */
	public static function releaseAsset():{name:String, topDir:String, sha256:String} {
		var found = PinnedTool.hostAsset({
			platform: "windows-x86_64.zip",
			sha256: "d163cd3ab4959b0a53fa8988f2ddbd2e6c501658201e6a154386bad9dbe4f836"
		}, {
			platform: "windows-arm64.zip",
			sha256: "fa648fd417f44e6cb08928964a480ade0d18df421f9b623639dba22f9b301e4e"
		}, {
			platform: "macos-universal.tar.gz",
			sha256: "330b9514f5112e5ed4fb08b8b05803b776fd9b539a6ae12927d14dcc0ee2ba8d"
		}, {
			platform: "linux-x86_64.tar.gz",
			sha256: "5a1133ff103c71eb5120e2cc3de922733e7d8a26a98ae716397e8676adb367bf"
		}, {
			platform: "linux-aarch64.tar.gz",
			sha256: "b4cc788d63112b2749b40627e719eb5d3b8ed8f00c36d77189f4019cfe64bc9e"
		});
		var name = 'cmake-$VERSION-${found.platform}';
		return {name: name, topDir: name.removeSuffix(".zip").removeSuffix(".tar.gz"), sha256: found.sha256};
	}
}
