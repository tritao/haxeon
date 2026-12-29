package platform;

import std.bytes.Bytes;
import std.fs.EntryKind;
import std.fs.FileError;
import std.fs.Files;
import std.fs.Path;

/** `path` as an absolute path: its links resolved on POSIX, resolved against the working directory on Windows. */
@:hlNative("haxeon_runtime", "__fs_absolute")
internal extern function nativeAbsolute(path:String):Null<String>;

/** Eleven Ints (gid, uid, atime, mtime, ctime, size, dev, ino, nlink, rdev, mode), times in seconds, or null. */
@:hlNative("haxeon_runtime", "__fs_stat")
internal extern function nativeStat(path:String):Null<Array<Int>>;

/**
 * The command line's and the build's view of the filesystem: `std.fs` for callers that treat a failure as exceptional,
 * with the path in the message. `std.fs.Files` answers the same operations with a `Result`.
 */
class HostFiles {
	/** Whether a file or directory is at `path`. An empty path names nothing. */
	public static function exists(path:String):Bool
		return path != "" && Files.metadata(path).match(Ok(_));

	public static function isDirectory(path:String):Bool
		return path != "" && switch Files.metadata(path) {
			case Ok(metadata): metadata.isDirectory();
			case Err(_): false;
		}

	/** What exists at `path`, as an absolute path (see `nativeAbsolute`). */
	public static function fullPath(path:String):String {
		var resolved = nativeAbsolute(path);
		if (resolved == null)
			throw failed("resolve path", path, errorOf(path));
		return resolved;
	}

	/** A relative `path` joined onto the working directory, whether it exists or not; an absolute one as it is. */
	public static function absolutePath(path:String):String {
		if (isRooted(path))
			return path;
		return Files.workingDirectory().join(path).collapsed().toString();
	}

	/** The names in the directory `path`, without `.` and `..`, in no particular order. */
	public static function readDirectory(path:String):Array<String>
		return switch Files.list(path) {
			case Ok(entries): [for (entry in entries) entry.name];
			case Err(error): throw failed("read directory", path, error);
		}

	/** The file's status: what `std.fs.Metadata` does not report (change time, device, inode, mode) included. */
	public static function status(path:String):FileStatus {
		var values = nativeStat(path);
		if (values == null)
			throw failed("stat", path, errorOf(path));
		return FileStatus(values);
	}

	/** Creates `path` and any of its parents that do not exist. */
	public static function createDirectory(path:String):Void {
		if (path == "")
			return;
		switch Files.createDirectory(path) {
			case Ok(_):
			case Err(error):
				throw failed("create directory", path, error);
		}
	}

	/** Deletes the file `path`; a directory is an error. */
	public static function deleteFile(path:String):Void {
		if (isRealDirectory(path))
			throw failed("delete file", path, IsADirectory);
		check(Files.delete(path), "delete file", path);
	}

	/** Removes the empty directory `path`. */
	public static function deleteDirectory(path:String):Void {
		if (Files.linkMetadata(path).match(Ok(_)) && !isRealDirectory(path))
			throw failed("delete directory", path, NotADirectory);
		check(Files.delete(path), "delete directory", path);
	}

	/** Moves the file or directory `path` to `target`, replacing a file there. */
	public static function rename(path:String, target:String):Void
		check(Files.rename(path, target), 'rename "$path" to', target);

	public static function readText(path:String):String
		return switch Files.readText(path) {
			case Ok(text): text;
			case Err(error): throw failed("read", path, error);
		}

	public static function readBytes(path:String):Bytes
		return switch Files.read(path) {
			case Ok(bytes): bytes;
			case Err(error): throw failed("read", path, error);
		}

	public static function writeText(path:String, text:String):Void
		check(Files.writeText(path, text), "write", path);

	public static function appendText(path:String, text:String):Void
		check(Files.appendText(path, text), "append to", path);

	public static function writeBytes(path:String, bytes:Bytes):Void
		check(Files.write(path, bytes), "write", path);

	public static function copy(source:String, target:String):Void
		writeBytes(target, readBytes(source));

	static function isRealDirectory(path:String):Bool
		return switch Files.linkMetadata(path) {
			case Ok(metadata): metadata.kind == EntryKind.Directory;
			case Err(_): false;
		}

	/** Why `path` could not be described, for the natives that answer only null. */
	static function errorOf(path:String):FileError
		return switch Files.metadata(path) {
			case Err(error): error;
			case Ok(_): FileError.Unsupported;
		}

	static function isRooted(path:String):Bool {
		if (path.isEmpty())
			return false;
		if (path.startsWith("/") || path.startsWith("\\"))
			return true;
		var bytes = path.utf8Bytes();
		return bytes.length > 2 && bytes.get(1) == ":".code;
	}

	static function check(result:Result<Void, FileError>, operation:String, path:String):Void
		switch result {
			case Ok(_):
			case Err(error):
				throw failed(operation, path, error);
		}

	static function failed(operation:String, path:String, error:FileError):Exception
		return Exception('Could not $operation "$path": ${error.describe()}');
}
