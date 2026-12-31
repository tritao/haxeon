package build.native;

import compiler.core.Paths;
import compiler.core.UsageError;
import platform.HostFiles;
import platform.HostSystem;
import platform.UserCache;
import project.Sdk;
import runtime.NumberText;
import std.fs.Files;
import std.process.Environment;

/**
 * Resolves the Ninja executable for native builds: prefers a system `ninja` on `PATH` (or `HAXEON_NINJA`), then a
 * pinned copy under `<checkout|sdk>/.tools/ninja` or the user cache, and lazily downloads the pinned Ninja release
 * when none is installed yet.
 */
class NinjaToolchain {
	public static inline final VERSION = "1.13.2";

	static final versionsMutex = new std.thread.Mutex();
	static final versions = new Map<String, String>();

	/** Directory where Haxeon caches a lazily downloaded Ninja binary. */
	public static function installRoot(home:String):String {
		var source = home != "" && HostFiles.exists(Paths.join([home, Sdk.MANIFEST])) ? Sdk.source(home) : null;
		if (source != null)
			return Paths.normalize(Paths.join([source, ".tools", "ninja"]));
		return Paths.normalize(Paths.join([UserCache.directory("toolchains"), 'ninja-$VERSION']));
	}

	/** Path to the cached/pinned Ninja executable inside `installRoot(home)`. */
	public static function pinnedExecutable(home:String):String
		return Paths.join([installRoot(home), HostSystem.isWindows() ? "ninja.exe" : "ninja"]);

	/**
	 * Resolves an existing runnable Ninja executable without downloading:
	 * 1. `HAXEON_NINJA` environment override
	 * 2. System `ninja` on `PATH` (including Visual Studio's bundled Ninja once `MsvcEnvironment` is active)
	 * 3. Pinned `.tools/ninja/ninja(.exe)` or user-cache Ninja
	 */
	public static function resolveExisting(home:String):Null<String> {
		var overridePath = Environment.variable("HAXEON_NINJA");
		if (overridePath != null && overridePath != "") {
			if (version(overridePath) != null)
				return overridePath;
			throw new UsageError('HAXEON_NINJA points to "$overridePath", which could not be executed');
		}
		if (version("ninja") != null)
			return "ninja";
		var pinned = pinnedExecutable(home);
		if (HostFiles.exists(pinned) && version(pinned) != null)
			return pinned;
		return null;
	}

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
	public static function version(executable:String):Null<String> {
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
		var asset = releaseAsset(),
			customUrl = Environment.variable("HAXEON_NINJA_URL"),
			hasCustom = customUrl != null && customUrl != "",
			url:String = customUrl != null && customUrl != "" ? customUrl
				: 'https://github.com/ninja-build/ninja/releases/download/v$VERSION/${asset.name}',
			dir = installRoot(home),
			archive = Paths.join([dir, 'ninja-$VERSION-${asset.name}.zip']);
		HostFiles.createDirectory(dir);
		ToolchainInstaller.downloadVerified(url, archive, hasCustom ? null : asset.sha256);
		ToolchainInstaller.extractArchive(archive, dir);
		if (HostFiles.exists(archive))
			HostFiles.deleteFile(archive);
		if (!HostSystem.isWindows() && HostFiles.exists(destination))
			_ = Files.setExecutable(destination);
		if (!HostFiles.exists(destination) || version(destination) == null)
			throw new UsageError('Failed to install Ninja $VERSION at $destination; install ninja on PATH or set HAXEON_NINJA');
		return destination;
	}

	static function releaseAsset():{name:String, sha256:String} {
		if (HostSystem.isWindows()) {
			var arch = (Environment.variable("PROCESSOR_ARCHITECTURE") ?? "").toLowerCase();
			return arch.contains("arm") ? {
				name: "ninja-winarm64.zip",
				sha256: "e52f0bdef9dfb1003229dbd6508a508c4073fd017247002adc66e5e806cb0391"
			} : {
				name: "ninja-win.zip",
				sha256: "07fc8261b42b20e71d1720b39068c2e14ffcee6396b76fb7a795fb460b78dc65"
			};
		}
		if (HostSystem.systemName() == "Mac")
			return {name: "ninja-mac.zip", sha256: "c99048673aa765960a99cf10c6ddb9f1fad506099ff0a0e137ad8960a88f321b"};
		var machine = (HostCommand.text("uname", ["-m"]) ?? "x86_64").toLowerCase();
		if (machine == "aarch64" || machine == "arm64")
			return {
				name: "ninja-linux-aarch64.zip",
				sha256: "fd2cacc8050a7f12a16a2e48f9e06fca5c14fc4c2bee2babb67b58be17a607fc"
			};
		return {
			name: "ninja-linux.zip",
			sha256: "5749cbc4e668273514150a80e387a957f933c6ed3f5f11e03fb30955e2bbead6"
		};
	}
}
