package portable.io;

import sys.FileSystem;

/** Directory trees on disk. */
class FileTree {
	/**
	 * Deletes `path` and everything under it, and does nothing when it does not exist. A symbolic link, `path` itself or one in
	 * the tree, is deleted and what it points to left alone. A Git checkout is deleted too: Git writes its objects read-only and
	 * Windows deletes no read-only file, so when it refuses one the tree's read-only attributes are cleared.
	 */
	public static function remove(path:String):Void {
		if (Sys.systemName() != "Windows") {
			removeTree(path);
			return;
		}
		try
			removeTree(path)
		catch (_:haxe.Exception) {
			Sys.command("attrib", ["-R", StringTools.replace(path, "/", "\\") + "\\*", "/S", "/D"]);
			removeTree(path);
		}
	}

	/** `remove` for a temporary tree: what cannot be deleted is left behind. */
	public static function removeQuietly(path:String):Void {
		try
			remove(path)
		catch (_:haxe.Exception) {}
	}

	#if haxeon
	static function removeTree(path:String):Void
		switch std.fs.Files.removeTree(std.fs.Path.of(path)) {
			case Ok():
			case Err(error):
				throw new haxe.Exception('cannot delete "$path": ${error.describe()}');
		}
	#else
	static function removeTree(path:String):Void {
		// Stock Haxe cannot ask whether `path` is a link, but deleting it as a file deletes a link and refuses a directory.
		try {
			FileSystem.deleteFile(path);
			return;
		} catch (error:haxe.Exception) {
			if (!FileSystem.exists(path))
				return;
			if (!FileSystem.isDirectory(path))
				throw error;
		}
		for (entry in FileSystem.readDirectory(path))
			removeTree(path + "/" + entry);
		FileSystem.deleteDirectory(path);
	}
	#end
}
