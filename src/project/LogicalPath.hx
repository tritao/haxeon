package project;

import platform.HostFiles;
import std.fs.Files;
import compiler.core.Paths;

/**
 * Paths as a project spells them: absolute, with `.` and `..` collapsed in the text, and symlinks not followed. A workspace may link
 * a directory from another place (a worktree's submodule, say); what is recorded relative to the workspace then has to name the
 * link, as it names the directory where that is a real one. Where two paths are compared, their targets are (`identity`).
 */
class LogicalPath {
	/** `path`, from the current directory when it is relative. */
	public static function absolute(path:String):String
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([Files.workingDirectory().toString(), path]));

	/**
	 * `path`, from the directory `base` when it is relative. A `..` that leaves a linked `base` names the directory beside the
	 * link; when nothing is there, but there is beside the link's target, it names that.
	 */
	public static function resolve(base:String, path:String):String {
		var logical = absolute(Paths.isAbsolute(path) ? path : Paths.join([base, path]));
		if (!path.contains("..") || Paths.isAbsolute(path) || HostFiles.exists(logical) || !HostFiles.exists(base))
			return logical;
		var physical = Paths.normalize(Paths.join([HostFiles.fullPath(base), path]));
		return HostFiles.exists(physical) ? physical : logical;
	}

	/** `logical` when it names what `physical`, a path without symlinks, does; else `physical`. */
	public static function naming(physical:String, logical:String):String
		return identity(logical) == Paths.normalize(physical) ? logical : physical;

	/** The path without symlinks, the same for every spelling of one file. The file itself need not exist yet. */
	public static function identity(path:String):String {
		var logical = absolute(path);
		if (HostFiles.exists(logical))
			return Paths.normalize(HostFiles.fullPath(logical));
		var directory = Paths.directory(logical);
		return HostFiles.exists(directory) ? Paths.normalize(Paths.join([
			HostFiles.fullPath(directory),
			Paths.withoutDirectory(logical)
		])) : logical;
	}
}
