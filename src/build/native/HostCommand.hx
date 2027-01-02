package build.native;

import build.execution.AtomicFile;
import compiler.core.Paths;
import compiler.core.TextDigest;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.UserCache;
import std.bytes.Bytes;
import std.process.Environment;
import std.thread.Mutex;

/** Runs a short host command, such as a tool's version query, and reads what it printed. */
class HostCommand {
	/** Default wall-clock cap for short host probes so a hung tool never stalls a build indefinitely. */
	static inline final DEFAULT_TIMEOUT_SECONDS:Float = 30.0;

	static inline final PROBE_CACHE_FORMAT = 1;
	static final probeCacheMutex = new Mutex();
	static final probeCache = new Map<String, {value:Null<String>}>();

	/**
	 * Standard output of a command that exited with status 0, or null when it failed, timed out, or could not start.
	 * With `arguments` null the command line goes to the shell (`cmd /C` on Windows). Standard error is drained
	 * concurrently through `ProcessRunner.captureBytes` so a noisy tool cannot deadlock its pipe.
	 */
	public static function output(command:String, arguments:Null<Array<String>>, ?cwd:String,
			timeoutSeconds:Float = DEFAULT_TIMEOUT_SECONDS):Null<Bytes> {
		var result = ProcessRunner.captureBytes(command, arguments, cwd, timeoutSeconds);
		return result.status == 0 && !result.timedOut && result.error == null ? result.stdout : null;
	}

	/** `output` as trimmed UTF-8 text without carriage returns. */
	public static function text(command:String, arguments:Null<Array<String>>, ?cwd:String,
			timeoutSeconds:Float = DEFAULT_TIMEOUT_SECONDS):Null<String> {
		var bytes = output(command, arguments, cwd, timeoutSeconds);
		if (bytes == null)
			return null;
		var text = bytes.toString();
		if (text.contains("\r"))
			text = text.replace("\r", "");
		return text.trim();
	}

	/**
	 * Like `text`, but caches the probe result in memory and under `UserCache.directory("tool-probes")`, keyed by the
	 * resolved executable's path and stat signature, any `extraTools` resolved on `PATH`, and `arguments`. Avoids
	 * re-spawning toolchain version/capability probes (`cc --version`, `cc -fuse-ld=lld -Wl,--version`, `ninja --version`,
	 * `objcopy --version`) on every cold build while invalidating immediately whenever a tool is upgraded or `PATH` changes.
	 */
	public static function cachedText(command:String, arguments:Array<String>, ?extraTools:Array<String>,
			timeoutSeconds:Float = DEFAULT_TIMEOUT_SECONDS):Null<String> {
		var resolved = resolveTool(command);
		if (resolved == null)
			return text(command, arguments, null, timeoutSeconds);
		var keyParts:Array<String> = ['v$PROBE_CACHE_FORMAT', statSignature(resolved)];
		if (extraTools != null)
			for (tool in extraTools) {
				var toolPath = resolveTool(tool);
				keyParts.push(tool + "=" + (toolPath == null ? "missing" : statSignature(toolPath)));
			}
		for (arg in arguments)
			keyParts.push(arg);
		var key = TextDigest.sha256(keyParts.join("\n"));

		probeCacheMutex.acquire();
		var inMemory = probeCache.get(key);
		probeCacheMutex.release();
		if (inMemory != null)
			return inMemory.value;

		var cacheFile = Paths.join([UserCache.directory("tool-probes"), key + ".txt"]);
		if (HostFiles.exists(cacheFile)) {
			try {
				var raw = HostFiles.readText(cacheFile);
				if (!raw.isEmpty()) {
					var value:Null<String> = raw.startsWith("1") ? raw.removePrefix("1") : null;
					probeCacheMutex.acquire();
					probeCache.set(key, {value: value});
					probeCacheMutex.release();
					return value;
				}
			} catch (_:Exception) {}
		}

		var result = ProcessRunner.captureBytes(command, arguments, null, timeoutSeconds),
			value:Null<String> = null;
		if (result.status == 0 && !result.timedOut && result.error == null) {
			var decoded = result.stdout.toString();
			if (decoded.contains("\r"))
				decoded = decoded.replace("\r", "");
			value = decoded.trim();
		}
		if (!result.timedOut && result.error == null) {
			probeCacheMutex.acquire();
			probeCache.set(key, {value: value});
			probeCacheMutex.release();
			try AtomicFile.writeText(cacheFile, value == null ? "0" : "1" + value) catch (_:Exception) {}
		}
		return value;
	}

	static function resolveTool(command:String):Null<String> {
		if (command == "")
			return null;
		var normalized = Paths.normalize(command),
			windows = HostSystem.isWindows();
		if (normalized.contains("/"))
			return fileOrExe(normalized, windows);
		var search = Environment.variable("PATH");
		if (search == null)
			return null;
		for (entry in search.split(windows ? ";" : ":")) {
			if (entry.isEmpty())
				continue;
			var found = fileOrExe(Paths.join([Paths.normalize(entry), command]), windows);
			if (found != null)
				return found;
		}
		return null;
	}

	static function fileOrExe(path:String, windows:Bool):Null<String> {
		if (HostFiles.exists(path) && !HostFiles.isDirectory(path))
			return path;
		if (windows && !path.toLowerCase().endsWith(".exe")) {
			var withExe = path + ".exe";
			if (HostFiles.exists(withExe) && !HostFiles.isDirectory(withExe))
				return withExe;
		}
		return null;
	}

	static function statSignature(path:String):String {
		try {
			var stat = HostFiles.status(path);
			return '$path:${stat.size}:${stat.modifiedMilliseconds}:${stat.changedMilliseconds}';
		} catch (_:Exception) {
			return path;
		}
	}
}
