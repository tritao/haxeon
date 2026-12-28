package project;

import haxe.io.Path;
import sys.FileSystem;

/**
 * Paths as a project spells them: absolute, with `.` and `..` collapsed in the text, and symlinks not followed. A workspace may link
 * a directory from another place (a worktree's submodule, say); what is recorded relative to the workspace then has to name the
 * link, as it names the directory where that is a real one. Where two paths are compared, their targets are (`identity`).
 */
class LogicalPath {
	/** `path`, from the current directory when it is relative. */
	public static function absolute(path:String):String
		return Path.normalize(Path.isAbsolute(path) ? path : Path.join([Sys.getCwd(), path]));

	/**
	 * `path`, from the directory `base` when it is relative. A `..` that leaves a linked `base` names the directory beside the
	 * link; when nothing is there, but there is beside the link's target, it names that.
	 */
	public static function resolve(base:String, path:String):String {
		var logical = absolute(Path.isAbsolute(path) ? path : Path.join([base, path]));
		if (path.indexOf("..") < 0 || Path.isAbsolute(path) || FileSystem.exists(logical) || !FileSystem.exists(base))
			return logical;
		var physical = Path.normalize(Path.join([FileSystem.fullPath(base), path]));
		return FileSystem.exists(physical) ? physical : logical;
	}

	/** `logical` when it names what `physical`, a path without symlinks, does; else `physical`. */
	public static function naming(physical:String, logical:String):String
		return identity(logical) == Path.normalize(physical) ? logical : physical;

	/** The path without symlinks, the same for every spelling of one file. The file itself need not exist yet. */
	public static function identity(path:String):String {
		var logical = absolute(path);
		if (FileSystem.exists(logical))
			return Path.normalize(FileSystem.fullPath(logical));
		var directory = Path.directory(logical);
		return FileSystem.exists(directory) ? Path.normalize(Path.join([
			FileSystem.fullPath(directory),
			Path.withoutDirectory(logical)
		])) : logical;
	}
}
