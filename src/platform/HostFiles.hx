package platform;

import compiler.core.DiskFiles;
import compiler.core.Paths;
import runtime.SystemRandom;
import std.io.IoError;
import std.bytes.Bytes;
import std.fs.FileError;
import std.fs.FileHandle;
import std.fs.Files;
import std.fs.OpenMode;
import std.fs.Path;

/**
 * The command line's and the build's view of the filesystem: `compiler.core.DiskFiles`, whose operations these forward,
 * with the file status and the collapsed absolute paths only the host needs.
 */
class HostFiles {
	public static inline function exists(path:String):Bool
		return DiskFiles.exists(path);

	public static inline function isDirectory(path:String):Bool
		return DiskFiles.isDirectory(path);

	public static inline function fullPath(path:String):String
		return DiskFiles.fullPath(path);

	/** A relative `path` joined onto the working directory, whether it exists or not; an absolute one as it is. */
	public static function absolutePath(path:String):String {
		if (isRooted(path))
			return path;
		return Files.workingDirectory().join(path).collapsed().toString();
	}

	public static inline function readDirectory(path:String):Array<String>
		return DiskFiles.readDirectory(path);

	/** The file's status, following links; its times are cut to whole seconds, as `FileStatus` gives them. */
	public static function status(path:String):FileStatus
		return switch Files.metadata(path) {
			case Ok(stat) if (path != ""):
				FileStatus(Math.ffloor(stat.modified) * 1000.0, Math.ffloor(stat.changed) * 1000.0, stat.size.low,
					stat.device.low, stat.fileId.low, stat.mode);
			case Ok(_): throw failed("stat", path, NotFound);
			case Err(error): throw failed("stat", path, error);
		}

	public static inline function createDirectory(path:String):Void
		DiskFiles.createDirectory(path);

	public static inline function deleteFile(path:String):Void
		DiskFiles.deleteFile(path);

	public static inline function deleteDirectory(path:String):Void
		DiskFiles.deleteDirectory(path);

	public static inline function rename(path:String, target:String):Void
		DiskFiles.rename(path, target);

	public static inline function readText(path:String):String
		return DiskFiles.readText(path);

	public static inline function readBytes(path:String):Bytes
		return DiskFiles.readBytes(path);

	public static inline function open(path:String, mode:OpenMode):FileHandle
		return DiskFiles.open(path, mode);

	public static inline function readExactly(input:FileHandle, buffer:Bytes, offset:Int, length:Int):Void
		DiskFiles.readExactly(input, buffer, offset, length);

	public static inline function writeText(path:String, text:String):Void
		DiskFiles.writeText(path, text);

	public static inline function appendText(path:String, text:String):Void
		DiskFiles.appendText(path, text);

	public static inline function writeBytes(path:String, bytes:Bytes):Void
		DiskFiles.writeBytes(path, bytes);

	public static function copy(source:String, target:String):Void
		switch Files.copy(source, target) {
			case Ok(_):
			case Err(error):
				throw failed("copy", target, error);
		}

	/**
	 * Replaces `to` with a copy of `from`, keeping its POSIX permissions: the copy is staged beside `to` and renamed over
	 * it. On Windows, where a running executable or loaded DLL cannot be overwritten, `to` is first moved aside to
	 * `<to>.<retired>-<n>`; such copies are deleted once nothing holds them open. A failure leaves `to` as it was.
	 */
	public static function replaceFile(from:String, to:String, retired:String = "old"):Void {
		var directory = Paths.directory(to),
			suffix = SystemRandom.next(0x7FFFFFFF),
			staged = '$to.new-$suffix',
			backup = '$to.$retired-$suffix',
			movedAside = false;
		createDirectory(directory);
		try {
			copy(from, staged);
			if (HostSystem.isWindows() && exists(to)) {
				rename(to, backup);
				movedAside = true;
			}
			rename(staged, to);
		} catch (error:Exception) {
			if (exists(staged))
				try deleteFile(staged) catch (_:Exception) {}
			if (movedAside && !exists(to))
				try rename(backup, to) catch (_:Exception) {}
			throw error;
		}
		var prefix = '${Paths.withoutDirectory(to)}.$retired-';
		for (entry in readDirectory(directory == "" ? "." : directory))
			if (entry.startsWith(prefix))
				try deleteFile(Paths.join([directory, entry])) catch (_:Exception) {}
	}

	public static inline function readStream(path:String):String
		return DiskFiles.readStream(path);

	public static inline function written(result:Result<Void, IoError>):Void
		DiskFiles.written(result);

	static function isRooted(path:String):Bool {
		if (path.isEmpty())
			return false;
		if (path.startsWith("/") || path.startsWith("\\"))
			return true;
		var bytes = path.utf8Bytes();
		return bytes.length > 2 && bytes.get(1) == ":".code;
	}

	static function failed(operation:String, path:String, error:FileError):Exception
		return Exception('Could not $operation "$path": ${error.describe()}');
}
