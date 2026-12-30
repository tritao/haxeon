package build.execution;

import compiler.core.Paths;
import platform.HostFiles;
import platform.HostSystem;
import runtime.SystemRandom;
import std.bytes.Bytes;
import std.fs.Files;
import std.time.Clock;

/**
 * Files published whole: written under a name of their own beside the destination and renamed into place, so a concurrent
 * reader sees the old file or the new one, never a partial write.
 */
class AtomicFile {
	/**
	 * A fresh name beside `path`, tagged with `tag` so a stale one can be told apart. The time is floored as a float: the
	 * milliseconds since 1970 overflow a 32-bit `Int`.
	 */
	public static function uniqueTemp(path:String, tag:String):String
		return '$path.$tag.${Math.ffloor(Clock.unixTime() * 1000)}-${SystemRandom.next(0x7FFFFFFF)}';

	/**
	 * Moves `source` to `destination`, replacing it. Windows does not rename over an existing file, so it is deleted first. For
	 * up to `retries` seconds a failed rename is tried again: on Windows a rename fails while another program holds the file
	 * open without sharing its deletion, as an antivirus scanner does a file just written.
	 */
	public static function replaceFile(source:String, destination:String, retries:Float = 0):Void {
		var deadline = Clock.unixTime() + retries, pause = 0.02;
		while (true) {
			try {
				if (HostSystem.isWindows() && HostFiles.exists(destination))
					try HostFiles.deleteFile(destination) catch (_:Exception) {}
				HostFiles.rename(source, destination);
				return;
			} catch (error:Exception) {
				if (Clock.unixTime() >= deadline)
					throw error;
			}
			Clock.sleep(pause);
			pause = Math.min(pause * 2, 0.25);
		}
	}

	/**
	 * Writes `content` to `path` whole, creating its directory; the temporary file is removed when anything fails.
	 */
	public static function writeText(path:String, content:String):Void {
		Files.createDirectory(Paths.directory(path)).unwrap();
		written(path, Files.writeAtomicText(std.fs.Path.of(path), content));
	}

	/** Writes `content` to `path` whole, as `writeText` does text. */
	public static function writeBytes(path:String, content:Bytes):Void {
		Files.createDirectory(Paths.directory(path)).unwrap();
		written(path, Files.writeAtomic(std.fs.Path.of(path), content));
	}

	static function written(path:String, result:Result<Void, std.fs.FileError>):Void
		switch result {
			case Ok():
			case Err(error):
				throw new Exception('cannot write "$path": ${error.describe()}');
		}
}
