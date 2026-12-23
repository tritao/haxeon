package build.execution;

import haxe.io.Path;
import sys.FileSystem;

/** An entry of a directory (`Directories.entries`). */
typedef DirectoryEntry = {
	final name:String;

	/** Whether it is a directory, or a symbolic link to one. */
	final isDirectory:Bool;
}

/** Directory creation shared by the executor, whose worker threads may create the same path at once, and listing. */
class Directories {
	/**
	 * What the directory `path` holds, in no particular order. The kind of an entry comes with its name where the system gives it, so
	 * a walk of a large tree does not ask for each file's; throws when `path` cannot be read.
	 */
	public static function entries(path:String):Array<DirectoryEntry> {
		#if haxeon
		return switch std.fs.Files.list(std.fs.Path.of(path)) {
			case Ok(found):
				[
					for (entry in found)
						{
							name: entry.name,
							isDirectory: entry.kind == Directory
								|| (entry.kind == SymbolicLink && FileSystem.isDirectory(path + "/" + entry.name))
						}
				];
			case Err(error):
				throw new haxe.Exception('cannot list "$path": ${error.describe()}');
		}
		#else
		return [
			for (name in FileSystem.readDirectory(path))
				{name: name, isDirectory: FileSystem.isDirectory(path + "/" + name)}
		];
		#end
	}

	/**
	 * Create `path` and its missing parents. Another thread or process may create a directory
	 * between the existence check and the create, so a failed create is an error only when the
	 * directory still does not exist.
	 */
	public static function ensure(path:String):Void {
		if (path == null || path == "" || path == "." || FileSystem.exists(path))
			return;
		var parent = Path.directory(path);
		if (parent != path && parent != "")
			ensure(parent);
		if (!FileSystem.exists(path))
			try {
				FileSystem.createDirectory(path);
			} catch (error:haxe.Exception) {
				if (!FileSystem.exists(path))
					throw error;
			}
	}
}
