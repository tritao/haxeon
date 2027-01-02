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

/** What the pinned tools (CMake, Ninja, Zig) share: where one is installed, how it is found and how it is fetched. */
class PinnedTool {
	static final versionsMutex = new std.thread.Mutex();
	static final versions = new Map<String, String>();

	/** `<source>/.tools/<name>` for a checkout or SDK at `home`, else `<name>-<version>` in the user cache. */
	public static function installRoot(home:String, name:String, version:String):String {
		var source = home != "" && HostFiles.exists(Paths.join([home, Sdk.MANIFEST])) ? Sdk.source(home) : null;
		if (source != null)
			return Paths.normalize(Paths.join([source, ".tools", name]));
		return Paths.normalize(Paths.join([UserCache.directory("toolchains"), '$name-$version']));
	}

	/** The environment variable `name`, or null when it is unset or empty. */
	public static function environment(name:String):Null<String> {
		var value = Environment.variable(name);
		return value == "" ? null : value;
	}

	/** `<executable> --version` output, cached once found; null when it does not run. */
	public static function versionText(executable:String):Null<String> {
		versionsMutex.acquire();
		var known = versions.get(executable);
		versionsMutex.release();
		if (known != null)
			return known;
		var output = HostCommand.cachedText(executable, ["--version"]);
		if (output == null || output.isEmpty())
			return null;
		versionsMutex.acquire();
		versions.set(executable, output);
		versionsMutex.release();
		return output;
	}

	/**
	 * The executable to use without downloading one: the `variable` override (which must run), else `system` on `PATH`,
	 * else the installed `pinned` copy, the last two only when `accepts` them.
	 */
	public static function resolveExisting(variable:String, system:String, pinned:() -> Null<String>,
			accepts:String->Bool):Null<String> {
		var chosen = environment(variable);
		if (chosen != null) {
			if (versionText(chosen) != null)
				return chosen;
			throw new UsageError('$variable points to "$chosen", which could not be executed');
		}
		if (accepts(system))
			return system;
		var installed = pinned();
		return installed != null && HostFiles.exists(installed) && accepts(installed) ? installed : null;
	}

	/** Picks the release asset for this machine; an architecture that is not ARM64 counts as x86-64. */
	public static function hostAsset<T>(windows:T, windowsArm:T, mac:T, linux:T, linuxArm:T):T {
		if (HostSystem.isWindows())
			return (Environment.variable("PROCESSOR_ARCHITECTURE") ?? "").toLowerCase().contains("arm")
				? windowsArm : windows;
		if (HostSystem.isMac())
			return mac;
		var machine = (HostCommand.text("uname", ["-m"]) ?? "x86_64").toLowerCase();
		return machine == "aarch64" || machine == "arm64" ? linuxArm : linux;
	}

	/**
	 * Downloads `url` to `archive` and unpacks it at `root`. The `urlVariable` environment override replaces `url` and is
	 * not checked against `sha256`. With `topDir`, `root` is replaced by that directory of the archive (or its only entry);
	 * without it the archive is extracted into `root`. `label` is announced before downloading.
	 */
	public static function install(options:{
		label:Null<String>,
		urlVariable:String,
		url:String,
		sha256:Null<String>,
		archive:String,
		root:String,
		topDir:Null<String>
	}):Void {
		var custom = environment(options.urlVariable),
			root = options.root,
			archive = options.archive,
			topDir = options.topDir;
		HostFiles.createDirectory(Paths.directory(root));
		if (options.label != null)
			println('Downloading ${options.label} into $root');
		ToolchainInstaller.downloadVerified(custom ?? options.url, archive, custom != null ? null : options.sha256);
		var destination = topDir == null ? root : '$archive-stage';
		if (topDir != null)
			removeTree(destination);
		ToolchainInstaller.extractArchive(archive, destination);
		if (HostFiles.exists(archive))
			HostFiles.deleteFile(archive);
		if (topDir == null)
			return;
		var extracted = Paths.join([destination, topDir]);
		if (!HostFiles.exists(extracted)) {
			var entries = HostFiles.readDirectory(destination);
			if (entries.length == 1)
				extracted = Paths.join([destination, entries[0]]);
		}
		if (!HostFiles.exists(extracted)) {
			removeTree(destination);
			throw new InternalError('Extracted archive did not contain the expected directory $topDir');
		}
		removeTree(root);
		HostFiles.rename(extracted, root);
		_ = Files.removeTree(destination);
	}

	/** Sets the execute bit on a freshly extracted `executable`, whose archive may not have kept it. */
	public static function markExecutable(executable:String):Void {
		if (HostFiles.exists(executable))
			_ = Files.setExecutable(executable);
	}

	static function removeTree(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		switch Files.removeTree(path) {
			case Ok():
			case Err(error):
				throw new InternalError('Could not remove $path: ${error.describe()}');
		}
	}
}
