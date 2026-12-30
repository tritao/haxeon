package compiler.core;

import std.bytes.Bytes;
import std.fs.EntryKind;
import std.fs.FileError;
import std.fs.FileHandle;
import std.fs.Files;
import std.fs.Metadata;
import std.fs.OpenMode;
import std.io.IoError;
#if !wasm
import std.process.Environment;
#end

/**
 * The compiler's view of the filesystem: `std.fs` for callers that treat a failure as exceptional, with the path in the
 * message. An empty path names nothing. It is `platform.HostFiles` for the compiler, which may not import it.
 */
class DiskFiles {
	public static function exists(path:String):Bool
		return path != "" && Files.metadata(path).match(Ok(_));

	public static function isDirectory(path:String):Bool
		return path != "" && switch Files.metadata(path) {
			case Ok(metadata): metadata.isDirectory();
			case Err(_): false;
		}

	/**
	 * What exists at `path`, as an absolute path: its links resolved on POSIX, resolved against the working directory on
	 * Windows.
	 */
	public static function fullPath(path:String):String {
		if (path == "")
			throw failed("resolve path", path, NotFound);
		#if wasm
		var windows = false, found = Files.absolute(path);
		#else
		var windows = Environment.operatingSystem() == Windows,
			found = windows ? Files.absolute(path) : Files.canonical(path);
		#end
		return switch found {
			// The system spells a Windows path with `\\`, which the commands it is handed to may require.
			case Ok(full): windows ? full.toString().replace("/", "\\") : full.toString();
			case Err(error): throw failed("resolve path", path, error);
		}
	}

	/** A relative `path` joined onto the working directory, whether it exists or not; an absolute one as it is. */
	public static function absolutePath(path:String):String {
		if (Paths.isAbsolute(path))
			return path;
		return Paths.join([workingDirectory(), path]);
	}

	public static function workingDirectory():String
		return Files.workingDirectory().toString();

	/** The names in the directory `path`, without `.` and `..`, in no particular order. */
	public static function readDirectory(path:String):Array<String>
		return switch Files.list(path) {
			case Ok(entries): [for (entry in entries) entry.name];
			case Err(error): throw failed("read directory", path, error);
		}

	/** The size in bytes of the file `path`. */
	public static function size(path:String):Int
		return metadata(path).size.low;

	/** When `path` last changed, in whole seconds since the Unix epoch, as eviction orders compare them. */
	public static function modifiedSeconds(path:String):Float
		return Math.ffloor(metadata(path).modified);

	/** Creates `path` and any of its parents that do not exist. */
	public static function createDirectory(path:String):Void {
		if (path != "")
			check(Files.createDirectory(path), "create directory", path);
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

	/** `path` opened as a stream; the caller closes it. */
	public static function open(path:String, mode:OpenMode):FileHandle
		return switch FileHandle.open(path, mode) {
			case Ok(handle): handle;
			case Err(error): throw failed("open", path, error);
		}

	/** The text of `path` read to its end as a stream, for files that report no size (those of /proc). */
	public static function readStream(path:String):String {
		var file = open(path, Read);
		defer _ = file.close();
		return switch file.readText() {
			case Ok(text): text;
			case Err(error): throw Exception(error.describe());
		}
	}

	/** Fills `length` bytes of `buffer` from `offset`; throws when the file ends first. */
	public static function readExactly(input:FileHandle, buffer:Bytes, offset:Int, length:Int):Void {
		var done = 0;
		while (done < length) {
			var count = switch input.read(buffer, offset + done, length - done) {
				case Ok(count): count;
				case Err(error): throw Exception('Could not read the file: ${error.describe()}');
			}
			if (count == 0)
				throw Exception("Could not read the file: it ended early");
			done += count;
		}
	}

	/** Throws when a write to a stream, or its close, failed. */
	public static function written(result:Result<Void, IoError>):Void
		switch result {
			case Ok(_):
			case Err(error):
				throw Exception(error.describe());
		}

	static function metadata(path:String):Metadata
		return switch Files.metadata(path) {
			case Ok(metadata) if (path != ""): metadata;
			case Ok(_): throw failed("stat", path, NotFound);
			case Err(error): throw failed("stat", path, error);
		}

	static function isRealDirectory(path:String):Bool
		return switch Files.linkMetadata(path) {
			case Ok(metadata): metadata.kind == EntryKind.Directory;
			case Err(_): false;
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
