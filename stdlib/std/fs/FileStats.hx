package std.fs;

import std.bytes.Bytes;
import std.fs.FileNatives;

/**
 * The status of one file after another, following links, for checks that ask about thousands. `Files.metadata` allocates what
 * it answers; this hands the path to the runtime as it is and reads the answer into one reusable buffer. Each thread needs its
 * own instance.
 */
class FileStats {
	final answer = Bytes.alloc(FileNatives.METADATA_BYTES);

	/** Allocates one reusable metadata buffer for this thread. */
	public function new() {}

	/** Reads the status of `path`, which the other methods then give; false when there is none. */
	public inline function read(path:String):Bool {
		#if wasm
		var info = FileNatives.metadata(null, path, true);
		if (info == null)
			return false;
		answer.setInt32(FileNatives.METADATA_SIZE, info.size.toInt());
		answer.setDouble(FileNatives.METADATA_MODIFIED, info.modified);
		answer.setDouble(FileNatives.METADATA_CHANGED, info.changed);
		answer.setInt32(FileNatives.METADATA_DEVICE, info.device.toInt());
		answer.setInt32(FileNatives.METADATA_FILE_ID, info.fileId.toInt());
		return true;
		#else
		return FileNatives.nativeMetadata(null, path, true, answer);
		#end
	}

	/** The file's length in bytes, from the last successful `read`. */
	public inline function size():Int
		return answer.getInt32(FileNatives.METADATA_SIZE);

	/** Whole seconds since the Unix epoch. */
	public inline function modified():Float
		return Math.ffloor(answer.getDouble(FileNatives.METADATA_MODIFIED));

	/** The status change time, which no writer can put back; whole seconds. */
	public inline function changed():Float
		return Math.ffloor(answer.getDouble(FileNatives.METADATA_CHANGED));

	/** The filesystem device identifier, from the last successful `read`. */
	public inline function device():Int
		return answer.getInt32(FileNatives.METADATA_DEVICE);

	/** The file identifier (inode on POSIX), from the last successful `read`. */
	public inline function inode():Int
		return answer.getInt32(FileNatives.METADATA_FILE_ID);
}
