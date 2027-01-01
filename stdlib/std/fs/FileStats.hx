package std.fs;

import std.bytes.Bytes;
import std.fs.FileNatives;

/**
 * The status of one file after another, following links, for checks that ask about thousands. `Files.metadata` allocates what
 * it answers; this hands the path to the runtime as it is and reads the answer into one reusable buffer. Each thread needs its
 * own instance.
 */
class FileStats {
	final answer = Bytes.alloc(52);

	public function new() {}

	/** Reads the status of `path`, which the other methods then give; false when there is none. */
	public inline function read(path:String):Bool {
		#if wasm
		var info = FileNatives.metadata(null, path, true);
		if (info == null)
			return false;
		answer.setInt32(8, info.size.toInt());
		answer.setDouble(16, info.modified);
		answer.setDouble(24, info.changed);
		answer.setInt32(32, info.device.toInt());
		answer.setInt32(40, info.fileId.toInt());
		return true;
		#else
		return FileNatives.nativeMetadata(null, path, true, answer);
		#end
	}

	public inline function size():Int
		return answer.getInt32(8);

	/** Whole seconds since the Unix epoch. */
	public inline function modified():Float
		return Math.ffloor(answer.getDouble(16));

	/** The status change time, which no writer can put back; whole seconds. */
	public inline function changed():Float
		return Math.ffloor(answer.getDouble(24));

	public inline function device():Int
		return answer.getInt32(32);

	public inline function inode():Int
		return answer.getInt32(40);
}
