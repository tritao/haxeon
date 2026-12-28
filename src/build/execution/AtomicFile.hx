package build.execution;

import haxe.io.Bytes;
import haxe.io.Path;
import std.fs.Files;
import sys.FileSystem;
#if !haxeon
import sys.io.File;
#end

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
		return '$path.$tag.${Math.ffloor(Date.now().getTime())}-${Std.random(0x7FFFFFFF)}';

	/**
	 * Moves `source` to `destination`, replacing it. Windows does not rename over an existing file, so it is deleted first. For
	 * up to `retries` seconds a failed rename is tried again: on Windows a rename fails while another program holds the file
	 * open without sharing its deletion, as an antivirus scanner does a file just written.
	 */
	public static function replaceFile(source:String, destination:String, retries:Float = 0):Void {
		var deadline = Sys.time() + retries, pause = 0.02;
		while (true) {
			try {
				if (Sys.systemName() == "Windows" && FileSystem.exists(destination))
					try FileSystem.deleteFile(destination) catch (_:haxe.Exception) {}
				FileSystem.rename(source, destination);
				return;
			} catch (error:haxe.Exception) {
				if (Sys.time() >= deadline)
					throw error;
			}
			Sys.sleep(pause);
			pause = Math.min(pause * 2, 0.25);
		}
	}

	/**
	 * Writes `content` to `path` whole, creating its directory; the temporary file is removed when anything fails. Haxeon
	 * writes through `std.fs.Files.writeAtomicText`, which names its own temporary file, so `tag` is for stock Haxe only.
	 */
	public static function writeText(path:String, content:String, tag:String = "tmp"):Void {
		Files.createDirectory(Path.directory(path)).unwrap();
		#if haxeon
		written(path, std.fs.Files.writeAtomicText(std.fs.Path.of(path), content));
		#else
		writeTemporary(path, tag, temporary -> File.saveContent(temporary, content));
		#end
	}

	/** Writes `content` to `path` whole, as `writeText` does text. */
	public static function writeBytes(path:String, content:Bytes, tag:String = "tmp"):Void {
		Files.createDirectory(Path.directory(path)).unwrap();
		#if haxeon
		written(path, std.fs.Files.writeAtomic(std.fs.Path.of(path), content));
		#else
		writeTemporary(path, tag, temporary -> File.saveBytes(temporary, content));
		#end
	}

	#if haxeon
	static function written(path:String, result:Result<Void, std.fs.FileError>):Void
		switch result {
			case Ok():
			case Err(error):
				throw new haxe.Exception('cannot write "$path": ${error.describe()}');
		}
	#else
	static function writeTemporary(path:String, tag:String, write:(String) -> Void):Void {
		var temporary = uniqueTemp(path, tag);
		try {
			write(temporary);
			replaceFile(temporary, path);
		} catch (error:haxe.Exception) {
			try
				if (FileSystem.exists(temporary))
					FileSystem.deleteFile(temporary)
			catch (_:haxe.Exception) {}
			throw error;
		}
	}
	#end
}
