package project.sources;

import compiler.core.Paths;
import platform.UserCache;

/** Locations for immutable dependency sources, intentionally separate from build outputs. */
class SourceCache {
	public static function root():String
		return UserCache.directory("sources", "HAXEON_SOURCE_CACHE");

	public static function gitRoot():String
		return Paths.join([root(), "git"]);

	public static function registryRoot():String
		return Paths.join([root(), "registry"]);

	public static function haxelibRoot():String
		return Paths.join([root(), "haxelib"]);

	public static function downloadsRoot():String {
		var sourceRoot = Paths.directory(root());
		return Paths.join([sourceRoot, "downloads"]);
	}

	public static function registryDownloadsRoot():String
		return Paths.join([registryRoot(), "downloads"]);
}
