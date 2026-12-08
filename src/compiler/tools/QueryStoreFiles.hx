package compiler.tools;

import haxe.io.Bytes;
import sys.FileSystem;
import sys.io.File;

/**
 * A query store on disk (ADR 0025 decision 6): a directory of numbered segments (`QueryDatabase.save`), loaded oldest first. A
 * segment is never written in place: it is written to a temporary file and renamed to the next number, and a compaction writes
 * a whole segment under the next number before it removes the older ones. A file a process reads is so never changed under it.
 */
class QueryStoreFiles {
	static inline final SUFFIX = ".segment";

	/** The segments of the store in `directory`, oldest first; none when there is no store. */
	public static function read(directory:String):Array<Bytes>
		return [for (number in numbers(directory)) File.getBytes(path(directory, number))];

	/** The paths of the store's segments in `directory`, newest first. */
	public static function newestFirst(directory:String):Array<String> {
		var paths = [for (number in numbers(directory)) path(directory, number)];
		paths.reverse();
		return paths;
	}

	/** Adds `segment` after the store's last. */
	public static function append(directory:String, segment:Bytes):Void
		write(directory, next(directory), segment);

	/** Replaces the store with `whole`, a segment written from everything (`QueryDatabase.save` with `whole`). */
	public static function replace(directory:String, whole:Bytes):Void {
		var older = numbers(directory);
		write(directory, next(directory), whole);
		for (number in older)
			FileSystem.deleteFile(path(directory, number));
	}

	/** How many segments the store has, which says when to compact it. */
	public static function count(directory:String):Int
		return numbers(directory).length;

	static function write(directory:String, number:Int, segment:Bytes):Void {
		if (!FileSystem.exists(directory))
			FileSystem.createDirectory(directory);
		var target = path(directory, number), temporary = target + ".tmp." + Std.string(Std.random(0x3fffffff));
		File.saveBytes(temporary, segment);
		CompilerDriver.replaceFile(temporary, target);
	}

	static function next(directory:String):Int {
		var numbers = numbers(directory);
		return numbers.length == 0 ? 1 : numbers[numbers.length - 1] + 1;
	}

	static function numbers(directory:String):Array<Int> {
		if (!FileSystem.exists(directory) || !FileSystem.isDirectory(directory))
			return [];
		var result:Array<Int> = [];
		for (name in FileSystem.readDirectory(directory))
			if (StringTools.endsWith(name, SUFFIX)) {
				var number = Std.parseInt(name.substr(0, name.length - SUFFIX.length)) ?? 0;
				if (number > 0)
					result.push(number);
			}
		result.sort((left, right) -> left - right);
		return result;
	}

	static function path(directory:String, number:Int):String
		return haxe.io.Path.join([directory, StringTools.lpad(Std.string(number), "0", 8) + SUFFIX]);
}
