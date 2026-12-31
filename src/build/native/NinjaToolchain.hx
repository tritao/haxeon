package build.native;

import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import runtime.NumberText;
import std.process.Environment;

/**
 * Resolves the Ninja executable for native builds: prefers a system `ninja` on `PATH` (or `HAXEON_NINJA`), then a
 * pinned copy under `<checkout|sdk>/.tools/ninja` or the user cache, and lazily downloads the pinned Ninja release
 * when none is installed yet.
 */
class NinjaToolchain {
	public static inline final VERSION = "1.13.2";

	/** Directory where Haxeon caches a lazily downloaded Ninja binary. */
	public static function installRoot(home:String):String
		return PinnedTool.installRoot(home, "ninja", VERSION);

	/** Path to the cached/pinned Ninja executable inside `installRoot(home)`. */
	public static function pinnedExecutable(home:String):String
		return Paths.join([installRoot(home), HostSystem.isWindows() ? "ninja.exe" : "ninja"]);

	/**
	 * Resolves an existing runnable Ninja executable without downloading:
	 * 1. `HAXEON_NINJA` environment override
	 * 2. System `ninja` on `PATH` (including Visual Studio's bundled Ninja once `MsvcEnvironment` is active)
	 * 3. Pinned `.tools/ninja/ninja(.exe)` or user-cache Ninja
	 */
	public static function resolveExisting(home:String):Null<String>
		return PinnedTool.resolveExisting("HAXEON_NINJA", "ninja", () -> pinnedExecutable(home),
			executable -> version(executable) != null);

	/**
	 * Returns a runnable Ninja executable, preferring system `ninja` first and falling back to a lazily downloaded
	 * pinned Ninja release when no system or cached Ninja is available.
	 */
	public static function require(home:String):String {
		var existing = resolveExisting(home);
		if (existing != null)
			return existing;
		return ensureDownloaded(home);
	}

	/** Output of `<executable> --version`, cached once found. */
	public static function version(executable:String):Null<String>
		return PinnedTool.versionText(executable);

	/** Ninja 1.13+ implements the GNU jobserver client, letting builds share Haxeon's token pool. */
	public static function supportsJobserver(executable:String):Bool {
		var v = version(executable);
		if (v == null)
			return false;
		var parts = v.split("."),
			major = NumberText.parseIntPrefix(parts[0]),
			minor = parts.length > 1 ? NumberText.parseIntPrefix(parts[1]) : 0;
		return major != null && minor != null && (major > 1 || (major == 1 && minor >= 13));
	}

	/** Lazily downloads and verifies the pinned Ninja release archive into `installRoot(home)`. */
	public static function ensureDownloaded(home:String):String {
		var destination = pinnedExecutable(home);
		if (HostFiles.exists(destination) && version(destination) != null)
			return destination;
		var asset = releaseAsset(), dir = installRoot(home);
		PinnedTool.install({
			label: null,
			urlVariable: "HAXEON_NINJA_URL",
			url: 'https://github.com/ninja-build/ninja/releases/download/v$VERSION/${asset.name}',
			sha256: asset.sha256,
			archive: Paths.join([dir, 'ninja-$VERSION-${asset.name}']),
			root: dir,
			topDir: null
		});
		PinnedTool.markExecutable(destination);
		if (!HostFiles.exists(destination) || version(destination) == null)
			throw new UsageError('Failed to install Ninja $VERSION at $destination; install ninja on PATH or set HAXEON_NINJA');
		return destination;
	}

	static function releaseAsset():{name:String, sha256:String} return PinnedTool.hostAsset({
		name: "ninja-win.zip",
		sha256: "07fc8261b42b20e71d1720b39068c2e14ffcee6396b76fb7a795fb460b78dc65"
	}, {
		name: "ninja-winarm64.zip",
		sha256: "e52f0bdef9dfb1003229dbd6508a508c4073fd017247002adc66e5e806cb0391"
	}, {
		name: "ninja-mac.zip",
		sha256: "c99048673aa765960a99cf10c6ddb9f1fad506099ff0a0e137ad8960a88f321b"
	}, {
		name: "ninja-linux.zip",
		sha256: "5749cbc4e668273514150a80e387a957f933c6ed3f5f11e03fb30955e2bbead6"
	}, {
		name: "ninja-linux-aarch64.zip",
		sha256: "fd2cacc8050a7f12a16a2e48f9e06fca5c14fc4c2bee2babb67b58be17a607fc"
	});
}
