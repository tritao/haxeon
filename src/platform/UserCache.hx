package platform;

import compiler.core.Paths;
import std.fs.Files;
import std.process.Environment;

/** The user's Haxeon cache, `Regex.compile(".haxeon").unwrap()` (under `USERPROFILE` on Windows): what every project and SDK of the user shares. */
class UserCache {
	/**
	 * The cache's directory `name`, or the directory the environment variable `variable` names when it is set. Without a user home it is under
	 * the working directory.
	 */
	public static function directory(name:String, ?variable:String):String {
		var configured = variable == null ? null : Environment.variable(variable);
		if (configured != null && !configured.isEmpty())
			return Paths.normalize(configured);
		var home = Environment.variable(HostSystem.isWindows() ? "USERPROFILE" : "HOME");
		if (home == null || home.isEmpty())
			home = Files.workingDirectory().toString();
		return Paths.join([home, ".haxeon", "cache", name]);
	}
}
