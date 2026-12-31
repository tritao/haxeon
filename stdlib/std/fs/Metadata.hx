package std.fs;

/** What `Files.metadata` reads about a path. */
class Metadata {
	/** What is at the path. */
	public final kind:EntryKind;

	/** The size in bytes, of a file; 0 for a directory. */
	public final size:Int64;

	/** The last modification, in seconds since 1970-01-01 UTC, with the fraction the system keeps. */
	public final modified:Float;

	/**
	 * When its status last changed (content, permissions, owner or name), in seconds as `modified`. A program cannot set
	 * it, so it tells apart a file rewritten with an old modification time restored.
	 */
	public final changed:Float;

	/** The device (on Windows, the volume's serial number) that holds it; 0 where there is none, as on Wasm. */
	public final device:Int64;

	/** Its number on that device (POSIX inode, Windows file index), which with `device` names one file; 0 where none. */
	public final fileId:Int64;

	/**
	 * The POSIX type and permission bits (`st_mode`), such as `0o100644`. Windows has none: there it says directory or
	 * file, and whether it is read-only.
	 */
	public final mode:Int;

	/** Metadata of a `kind` of `size` bytes, last modified at `modified`; the rest is what `Files.metadata` also reads. */
	public function new(kind:EntryKind, size:Int64, modified:Float, changed:Float = 0, ?device:Int64, ?fileId:Int64,
			mode:Int = 0) {
		this.kind = kind;
		this.size = size;
		this.modified = modified;
		this.changed = changed;
		this.device = device ?? 0;
		this.fileId = fileId ?? 0;
		this.mode = mode;
	}

	/** Whether the path is a regular file. */
	public inline function isFile():Bool
		return kind == File;

	/** Whether the path is a directory. */
	public inline function isDirectory():Bool
		return kind == Directory;

	/** POSIX permission bits (`mode & 0777`), or `0` on platforms without permission bits. */
	public var permissions(get, never):Int;

	inline function get_permissions():Int
		return mode & 0x1FF;

	/** Whether any POSIX execute permission bit (`0111`) is set. */
	public inline function isExecutable():Bool
		return (mode & 0x49) != 0;
}
