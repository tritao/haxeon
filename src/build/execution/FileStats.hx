package build.execution;

import runtime.NativeHandle;
import std.bytes.Bytes;

/**
 * The status of one file after another, following links, for checks that ask about thousands. `platform.HostFiles.status`
 * normalizes each path and allocates what it answers; this hands the path to the runtime as it is and reads the answer into
 * one buffer. A thread of its own needs its own.
 */
class FileStats {
	final answer = Bytes.alloc(52);

	public function new() {}

	/** Reads the status of `path`, which the other methods then give; false when there is none. */
	public inline function read(path:String):Bool
		return metadata(null, path, true, answer);

	public inline function size():Int
		return answer.getInt32(8);

	/** Whole seconds since the Unix epoch, as `platform.FileStatus` cuts them. */
	public inline function modified():Float
		return Math.ffloor(answer.getDouble(16));

	/** The status change time, which no writer can put back; whole seconds. */
	public inline function changed():Float
		return Math.ffloor(answer.getDouble(24));

	public inline function device():Int
		return answer.getInt32(32);

	public inline function inode():Int
		return answer.getInt32(40);

	/** The layout of `std.fs.FileNatives.metadata`, which answers the same native. */
	@:hlNative("haxeon_runtime", "__fs_metadata")
	static extern function metadata(root:Null<NativeHandle<"hx_fs_root">>, path:String, follow:Bool,
			out:Bytes):Bool;
}
