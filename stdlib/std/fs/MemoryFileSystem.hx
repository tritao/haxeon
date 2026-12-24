package std.fs;

#if wasm
import runtime.MemoryFileSystem as Memory;
import std.bytes.Bytes;

/**
 * The in-memory filesystem that `Files`, `Root` and `FileHandle` work on in a Wasm program, for a host that keeps its files.
 * They live in module memory and vanish with the instance; to keep them, fill the store from the host's own storage before
 * the program uses it, then set `observer` to mirror every later change there. Only Wasm targets have it.
 *
 * Programs that just read and write files want `Files`, which works on every target and says why an operation failed. Here
 * an operation that cannot act answers false or null, except `getBytes` and `saveBytes`, which throw.
 *
 * Paths are absolute from "/" or relative to the working directory (`Files.workingDirectory`); repeated separators, "."
 * and ".." are normalized away. There are no symbolic links.
 */
class MemoryFileSystem {
	/**
	 * Told about each change after it happens, in order, whichever API made it; null, as at first, when nothing mirrors the
	 * store. There is one: setting it replaces the last. It is not told about what the store already holds.
	 */
	public static var observer(get, set):Null<MemoryFileSystemObserver>;

	static function get_observer():Null<MemoryFileSystemObserver>
		return Memory.observer;

	static function set_observer(value:Null<MemoryFileSystemObserver>):Null<MemoryFileSystemObserver>
		return Memory.observer = value;

	/** The absolute, normalized form of `path`, as the observer is given it. Nothing need be there. */
	public static function normalize(path:String):String
		return Memory.normalize(path);

	/** Whether a file or directory is at `path`. */
	public static function exists(path:String):Bool
		return Memory.exists(path);

	/** Whether a directory is at `path`. */
	public static function isDirectory(path:String):Bool
		return Memory.isDirectory(path);

	/** The names directly inside the directory `path`, sorted, or null when it is not a directory. */
	public static function readDirectory(path:String):Null<Array<String>>
		return Memory.readDirectory(path);

	/** Creates the directory `path`: false when something is already there, or its parent is not a directory. */
	public static function createDirectory(path:String):Bool
		return Memory.createDirectory(path);

	/** Removes the directory `path`: false when it is not a directory, has entries, or is the root. */
	public static function deleteDirectory(path:String):Bool
		return Memory.deleteDirectory(path);

	/** Removes the file `path`: false when no file is there. */
	public static function deleteFile(path:String):Bool
		return Memory.deleteFile(path);

	/**
	 * Moves a file, or a directory with all it holds, to `newPath`. A file may replace a file, and a directory an empty
	 * directory. False when nothing is at `path`, the parent of `newPath` is not a directory, what is at `newPath` cannot be
	 * replaced, or a directory would move into itself.
	 */
	public static function rename(path:String, newPath:String):Bool
		return Memory.rename(path, newPath);

	/** A copy of the bytes of the file `path`. Throws an `Exception` when no file is there. */
	public static function getBytes(path:String):Bytes
		return Memory.getBytes(path);

	/**
	 * Writes a copy of `content` to the file `path`, creating it or replacing what it held. Throws an `Exception` when a
	 * directory is there, or the parent of `path` is not a directory.
	 */
	public static function saveBytes(path:String, content:Bytes):Void
		Memory.saveBytes(path, content);
}

/**
 * Told about the changes to a `MemoryFileSystem`, each after it happens, with normalized absolute paths. An operation that
 * fails, or renames a path to itself, tells nothing.
 */
interface MemoryFileSystemObserver {
	/** The directory `path` was created; its parent was there before it. */
	function directoryCreated(path:String):Void;

	/**
	 * The file `path` was created or changed, and `content` is all it holds now. These bytes can be the store's own: copy
	 * them to keep them, and do not change them.
	 */
	function fileWritten(path:String, content:Bytes):Void;

	/** The file `path`, or the empty directory there, was deleted. */
	function removed(path:String):Void;

	/**
	 * What was at `path` is now at `newPath`, in place of any file or empty directory there. A directory takes all it holds
	 * with it, in this one call.
	 */
	function renamed(path:String, newPath:String):Void;
}
#end
