package workspace;

import compiler.core.InternalError;
import haxe.io.Path;
#if haxeon
import std.fs.Files;
import std.fs.Path as FsPath;
#end
import sys.FileSystem;

/**
 * The source files named on a command line. A directory stands for the `.hx` files under it: HashLink's native file read
 * crashes the process on a directory instead of failing, so commands that read user-given paths go through here first.
 */
class SourceFiles {
	/** What a Haxeon source file's name ends with. */
	public static inline final HAXEON = ".hx";

	/** What an HXON document's name ends with. */
	public static inline final HXON = ".hxon";

	/** Each path as a file, or when it is a directory the files under it whose names end with one of `suffixes`, in name order. */
	public static function expand(paths:Array<String>, ?suffixes:Array<String>):Array<String> {
		var wanted = suffixes ?? [HAXEON];
		var files:Array<String> = [];
		for (path in paths) {
			if (!FileSystem.exists(path))
				throw new InternalError('Source file not found: $path');
			if (FileSystem.isDirectory(path))
				collect(path, wanted, files);
			else
				files.push(path);
		}
		return files;
	}

	/** Throws unless `path` is a readable file; for options that name one file, such as a manifest. */
	public static function requireFile(path:String):String {
		if (!FileSystem.exists(path))
			throw new InternalError('File not found: $path');
		if (FileSystem.isDirectory(path))
			throw new InternalError('Expected a file but found a directory: $path');
		return path;
	}

	static function hasSuffix(name:String, suffixes:Array<String>):Bool {
		for (suffix in suffixes)
			if (StringTools.endsWith(name, suffix))
				return true;
		return false;
	}

	static function collect(directory:String, suffixes:Array<String>, into:Array<String>):Void {
		#if haxeon
		var found:Array<String> = [];
		switch Files.walk(FsPath.of(directory)) {
			case Ok(entries):
				for (entry in entries)
					if (entry.kind != Directory && hasSuffix(entry.name, suffixes))
						found.push(Path.join([directory, entry.name]));
			case Err(error):
				throw new InternalError('Could not read source directory $directory: $error');
		}
		found.sort(Reflect.compare);
		for (path in found)
			into.push(path);
		#else
		var names = FileSystem.readDirectory(directory);
		names.sort(Reflect.compare);
		for (name in names) {
			var path = Path.join([directory, name]);
			if (FileSystem.isDirectory(path))
				collect(path, suffixes, into);
			else if (hasSuffix(name, suffixes))
				into.push(path);
		}
		#end
	}
}
