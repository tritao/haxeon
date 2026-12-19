package runtime;

#if wasm
import std.bytes.Bytes;

/**
 * The Wasm filesystem behind `std.fs` (and so `sys.io.File` and `sys.FileSystem`)
 * and the `Sys` path operations. Files live in module memory and vanish with the instance, unless
 * a host keeps them: it can fill the store before the program uses it and set `observer` to
 * mirror every later change to storage of its own.
 *
 * Paths are absolute from "/" or relative to the working directory; repeated separators, "."
 * and ".." are normalized away. The boolean operations return false where they cannot act, and
 * `std.fs.FileNatives` tells why. Modification times are a per-session write counter rather than
 * wall-clock seconds; they only ever increase, which is what change detection needs.
 */
@:noWarning("throw-non-exception")
internal class MemoryFileSystem {
	/** Every file and directory by normalized path; the root always exists. */
	static final entries:Map<String, MemoryEntry> = ["/" => new MemoryEntry(null, 0)];
	static var clock = 0;
	static var workingDirectory = "/";

	/** Told about each change after it happens, in order; null when nothing mirrors the store. */
	public static var observer:Null<MemoryFileSystemObserver> = null;

	/** The absolute, normalized form of `path`. */
	public static function normalize(path:String):String {
		var source = path == null ? "" : path;
		if (!source.startsWith("/"))
			source = workingDirectory + "/" + source;
		var parts:Array<String> = [];
		for (part in source.split("/"))
			if (part == "..") {
				if (parts.length > 0)
					parts.pop();
			} else if (part != "" && part != ".")
				parts.push(part);
		return "/" + parts.join("/");
	}

	/** The working directory with a trailing separator, as HashLink reports it. */
	public static function getCwd():String
		return workingDirectory == "/" ? "/" : workingDirectory + "/";

	public static function setCwd(path:String):Bool {
		var target = normalize(path);
		if (!isDirectoryAt(target))
			return false;
		workingDirectory = target;
		return true;
	}

	public static function exists(path:String):Bool
		return entries.exists(normalize(path));

	public static function isDirectory(path:String):Bool
		return isDirectoryAt(normalize(path));

	/** Entry names directly inside a directory, sorted, or null when it is not a directory. */
	public static function readDirectory(path:String):Null<Array<String>> {
		var target = normalize(path);
		if (!isDirectoryAt(target))
			return null;
		var names:Array<String> = [];
		for (entry in entries.keys())
			if (entry != "/" && parentOf(entry) == target)
				names.push(entry.substr(entry.lastIndexOf("/") + 1));
		names.sort((first, second) -> first < second ? -1 : first > second ? 1 : 0);
		return names;
	}

	/** Creates a directory whose parent exists, as `mkdir` does. */
	public static function createDirectory(path:String):Bool {
		var target = normalize(path);
		if (entries.exists(target))
			return false;
		var parent = parentOf(target);
		if (!isDirectoryAt(parent))
			return false;
		entries.set(target, new MemoryEntry(null, ++clock));
		if (observer != null)
			observer.directoryCreated(target);
		return true;
	}

	/** Removes an empty directory. */
	public static function deleteDirectory(path:String):Bool {
		var target = normalize(path);
		if (target == "/" || !isDirectoryAt(target) || hasChildren(target))
			return false;
		entries.remove(target);
		if (observer != null)
			observer.removed(target);
		return true;
	}

	public static function deleteFile(path:String):Bool {
		var target = normalize(path);
		if (fileAt(target) == null)
			return false;
		entries.remove(target);
		if (observer != null)
			observer.removed(target);
		return true;
	}

	/**
	 * Moves a file or directory tree as POSIX `rename` does: a file may replace a file, and a
	 * directory may replace an empty directory.
	 */
	public static function rename(path:String, newPath:String):Bool {
		var source = normalize(path), target = normalize(newPath);
		var moving = entries.get(source), replaced = entries.get(target);
		if (source == "/" || moving == null || !isDirectoryAt(parentOf(target)))
			return false;
		if (source == target)
			return true;
		if (replaced != null) {
			var directory = moving.content == null;
			if (directory != (replaced.content == null) || directory && hasChildren(target))
				return false;
		}
		if (target.startsWith(source + "/"))
			return false;
		var prefix = source + "/";
		var inside = [for (entry in entries.keys()) if (entry.startsWith(prefix)) entry];
		for (entry in inside) {
			entries.set(target + entry.substr(source.length), entries.get(entry));
			entries.remove(entry);
		}
		entries.remove(source);
		entries.set(target, moving);
		if (observer != null)
			observer.renamed(source, target);
		return true;
	}

	/**
	 * `stat` fields in HashLink's order: gid, uid, atime, mtime, ctime, size, dev, ino, nlink,
	 * rdev, mode. Null when nothing exists at the path.
	 */
	public static function stat(path:String):Null<Array<Int>> {
		var entry = entries.get(normalize(path));
		if (entry == null)
			return null;
		var time = entry.modified;
		var size = entry.length;
		var mode = entry.content == null ? 0x41ED : 0x81A4;
		return [0, 0, time, time, time, size, 0, 0, 1, 0, mode];
	}

	public static function getBytes(path:String):Bytes {
		var entry = fileAt(normalize(path));
		if (entry == null)
			throw new Exception("Could not open source file");
		return entry.bytes();
	}

	/**
	 * Copies up to `length` bytes of the file at `path` from `position` into `into` at `offset`, without copying the rest
	 * of the file: how many, 0 at or past its end.
	 */
	public static function readAt(path:String, position:Int, into:Bytes, offset:Int, length:Int):Int {
		var entry = fileAt(normalize(path));
		if (entry == null)
			throw new Exception("Could not open source file");
		var count = position >= entry.length ? 0 : entry.length - position < length ? entry.length - position : length;
		if (count > 0)
			into.blit(offset, entry.held(), position, count);
		return count;
	}

	/**
	 * Writes `length` bytes of `source` from `offset` into the file at `path` from `position`, past its end too, where the
	 * gap reads as zero bytes. The file keeps room to grow, so a run of small writes costs what they write.
	 */
	public static function writeAt(path:String, position:Int, source:Bytes, offset:Int, length:Int):Void {
		var target = normalize(path), entry = fileAt(target);
		if (entry == null)
			throw new Exception("Could not open output file");
		var end = position + length;
		entry.reserve(end);
		entry.held().blit(position, source, offset, length);
		if (end > entry.length)
			entry.length = end;
		changed(target, entry);
	}

	/** How many bytes the file at `path` holds. */
	public static function lengthOf(path:String):Int {
		var entry = fileAt(normalize(path));
		if (entry == null)
			throw new Exception("Could not open source file");
		return entry.length;
	}

	/** Makes the file at `path` `length` bytes long, cutting it or adding zero bytes at its end. */
	public static function resize(path:String, length:Int):Void {
		var target = normalize(path), entry = fileAt(target);
		if (entry == null)
			throw new Exception("Could not open output file");
		entry.reserve(length);
		if (length < entry.length)
			entry.held().fill(length, entry.length - length, 0);
		entry.length = length;
		changed(target, entry);
	}

	public static function saveBytes(path:String, content:Bytes):Void {
		if (!store(normalize(path), content.sub(0, content.length)))
			throw new Exception("Could not open output file");
	}

	static function store(target:String, content:Bytes):Bool {
		if (isDirectoryAt(target) || !isDirectoryAt(parentOf(target)))
			return false;
		entries.set(target, new MemoryEntry(content, ++clock));
		if (observer != null)
			observer.fileWritten(target, content);
		return true;
	}

	static function changed(target:String, entry:MemoryEntry):Void {
		entry.modified = ++clock;
		if (observer != null)
			observer.fileWritten(target, entry.bytes());
	}

	static function isDirectoryAt(target:String):Bool {
		var entry = entries.get(target);
		return entry != null && entry.content == null;
	}

	static function fileAt(target:String):Null<MemoryEntry> {
		var entry = entries.get(target);
		return entry == null || entry.content == null ? null : entry;
	}

	static function hasChildren(directory:String):Bool {
		for (entry in entries.keys())
			if (entry != "/" && parentOf(entry) == directory)
				return true;
		return false;
	}

	static function parentOf(target:String):String {
		var separator = target.lastIndexOf("/");
		return separator <= 0 ? "/" : target.substr(0, separator);
	}
}

/**
 * Receives MemoryFileSystem changes with normalized absolute paths. A rename moves a whole tree, and a
 * directory is created only after its parent; `content` belongs to the store and must not be changed.
 */
internal interface MemoryFileSystemObserver {
	function directoryCreated(path:String):Void;
	function fileWritten(path:String, content:Bytes):Void;
	/** A file, or a directory that was empty. */
	function removed(path:String):Void;
	function renamed(path:String, newPath:String):Void;
}

/**
 * A file's bytes, the first `length` of `content`, which has room to grow; or null content for a directory. With its last
 * modification stamp.
 */
private class MemoryEntry {
	public var content:Null<Bytes>;
	public var length:Int;
	public var modified:Int;

	public function new(content:Null<Bytes>, modified:Int) {
		this.content = content;
		this.length = content == null ? 0 : content.length;
		this.modified = modified;
	}

	/** The file's bytes, a copy. */
	public function bytes():Bytes
		return held().sub(0, length);

	/** The bytes the file holds, room to grow included. */
	@:noWarning("throw-non-exception")
	public function held():Bytes {
		var bytes = content;
		if (bytes == null)
			throw new Exception("A directory has no bytes");
		return bytes;
	}

	/** Room for `size` bytes, growing by doubling; what is past `length` stays zero. */
	public function reserve(size:Int):Void {
		var bytes = held();
		if (size <= bytes.length)
			return;
		var capacity = bytes.length < 64 ? 64 : bytes.length;
		while (capacity < size)
			capacity *= 2;
		var grown = Bytes.alloc(capacity);
		grown.blit(0, bytes, 0, length);
		content = grown;
	}
}
#end
