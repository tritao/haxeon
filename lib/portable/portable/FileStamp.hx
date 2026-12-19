package portable;

import haxe.io.Bytes;

/**
 * What a file looks like from outside, as 32 bytes: its size, its modification and status-change times at the file system's
 * resolution (nanoseconds where it records them), its inode and device. Equal stamps before and after a read mean nothing
 * wrote the file meanwhile. On HashLink, under either compiler, the runtime reads it; in stock Haxe's interpreter, `stat`
 * at millisecond resolution.
 */
class FileStamp {
	/** The stamp's size in bytes. */
	public static inline final BYTES = 32;

	/** The stamp of the file at `path`, or null when there is none. */
	public static function read(path:String):Null<Bytes> {
		#if (haxeon && hl)
		var stamp = Bytes.alloc(BYTES);
		// Haxeon strings already own terminated UTF-8. Stock HashLink needs an encoded path.
		return nativeString(path, stamp.getData()) ? stamp : null;
		#elseif hl
		var stamp = Bytes.alloc(BYTES);
		var text = Bytes.ofString(path), name = Bytes.alloc(text.length + 1);
		name.blit(0, text, 0, text.length);
		name.set(text.length, 0);
		return native(name.getData(), stamp.getData()) ? stamp : null;
		#else
		var stat;
		try {
			stat = sys.FileSystem.stat(path);
		} catch (_:haxe.Exception) {
			return null;
		}
		var stamp = Bytes.alloc(BYTES);
		stamp.setInt32(0, stat.size);
		stamp.setInt32(4, 0);
		stamp.setDouble(8, stat.mtime.getTime());
		stamp.setDouble(16, stat.ctime.getTime());
		stamp.setInt32(24, stat.ino);
		stamp.setInt32(28, stat.dev);
		return stamp;
		#end
	}

	#if (haxeon && hl)
	@:hlNative("haxeon_runtime", "__sys_file_version_string")
	static function nativeString(path:String, stamp:hl.Bytes):Bool
		return false;
	#elseif hl
	@:hlNative("haxeon_runtime", "__sys_file_version")
	static function native(path:hl.Bytes, stamp:hl.Bytes):Bool
		return false;
	#end
}
