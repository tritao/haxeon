package driver;

import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import std.process.Environment;

/**
 * Single normalized path and portable temp-directory boundary for tests and the test driver,
 * so Windows (`\`, `TEMP`) and Unix (`/`, `TMPDIR`) stay consistent without ad-hoc path checks.
 */
class TestPaths {
	/** Portable normalized temporary root (`TMPDIR`, then `TEMP` on Windows, then `/tmp`). */
	public static function tempRoot():String {
		var parent = Environment.variable("TMPDIR");
		if (parent == null || parent == "")
			parent = HostSystem.systemName() == "Windows" ? Environment.variable("TEMP") : "/tmp";
		if (parent == null || parent == "")
			parent = "/tmp";
		return normalize(parent);
	}

	/** Normalizes path separators to `/` and collapses redundant segments. */
	public static inline function normalize(path:String):String
		return Paths.normalize(path);

	/** Resolves `path` via `FileSystem.fullPath` and normalizes separators to `/`. */
	public static inline function fullPath(path:String):String
		return Paths.normalize(HostFiles.fullPath(path));

	/** Whether two paths refer to the same normalized location. */
	public static inline function same(a:String, b:String):Bool
		return Paths.normalize(a) == Paths.normalize(b);
}
