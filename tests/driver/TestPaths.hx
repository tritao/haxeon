package driver;

import haxe.io.Path;
import sys.FileSystem;

/**
 * Single normalized path and portable temp-directory boundary for tests and the test driver,
 * so Windows (`\`, `TEMP`) and Unix (`/`, `TMPDIR`) stay consistent without ad-hoc path checks.
 */
class TestPaths {
	/** Portable normalized temporary root (`TMPDIR`, then `TEMP` on Windows, then `/tmp`). */
	public static function tempRoot():String {
		var parent = Sys.getEnv("TMPDIR");
		if (parent == null || parent == "")
			parent = Sys.systemName() == "Windows" ? Sys.getEnv("TEMP") : "/tmp";
		if (parent == null || parent == "")
			parent = "/tmp";
		return normalize(parent);
	}

	/** Normalizes path separators to `/` and collapses redundant segments. */
	public static inline function normalize(path:String):String
		return Path.normalize(path);

	/** Resolves `path` via `FileSystem.fullPath` and normalizes separators to `/`. */
	public static inline function fullPath(path:String):String
		return Path.normalize(FileSystem.fullPath(path));

	/** Whether two paths refer to the same normalized location. */
	public static inline function same(a:String, b:String):Bool
		return Path.normalize(a) == Path.normalize(b);
}
