package std.fs;

#if wasm
#error "std.fs.FileStamp is not available on Wasm: its filesystem belongs to one session, and nothing else writes to it"
#end
import runtime.RawBytes;
import std.bytes.Bytes;

/**
 * What a file looks like from outside, as 32 bytes: its size, its modification and status-change times at the file system's
 * resolution (nanoseconds where it records them), its inode and device. Equal stamps before and after a read mean nothing
 * wrote the file meanwhile, and an equal stamp later that it need not be read again.
 */
class FileStamp {
	/** The stamp's size in bytes. */
	public static inline final BYTES = 32;

	/** The stamp of the file at `path`, or null when there is none. */
	public static function read(path:String):Null<Bytes> {
		var stamp = Bytes.alloc(BYTES);
		return native(path, stamp.getData()) ? stamp : null;
	}

	@:hlNative("haxeon_runtime", "__sys_file_version_string")
	static extern function native(path:String, stamp:RawBytes):Bool;
}
