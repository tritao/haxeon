package compiler.backend.c;

import compiler.core.DiskFiles;
import std.bytes.Bytes;
import std.thread.Mutex;

/**
 * The directory a C build's files go to. A file whose text did not change is not written, so a C build compiles only what an edit
 * changed. Several threads may write different files at once.
 */
class HlcDirectory {
	static inline final COMPARED_BYTES = 65536;

	public final path:String;

	/** The blocks no comparison is using: as many are made as threads compare at once. */
	final blocks:Array<Bytes> = [];

	final lock = new Mutex();

	public function new(path:String) {
		this.path = path;
		DiskFiles.createDirectory(path);
	}

	/** Makes the file `name` hold the first `length` bytes of `bytes`; whether it did not already. */
	public function write(name:String, bytes:Bytes, length:Int):Bool {
		var file = path + "/" + name;
		if (DiskFiles.exists(file) && DiskFiles.size(file) == length && holds(file, bytes, length))
			return false;
		var output = DiskFiles.open(file, Write);
		try {
			DiskFiles.written(output.write(bytes, 0, length));
		} catch (error:Exception) {
			_ = output.close();
			throw error;
		}
		DiskFiles.written(output.close());
		return true;
	}

	/** Whether the file `file` of `length` bytes holds those of `bytes`, compared a block at a time. */
	function holds(file:String, bytes:Bytes, length:Int):Bool {
		lock.acquire();
		var spare = blocks.pop();
		lock.release();
		var block = spare ?? Bytes.alloc(COMPARED_BYTES),
			input = DiskFiles.open(file, Read),
			at = 0,
			same = true;
		try {
			while (same && at < length) {
				var count = length - at < block.length ? length - at : block.length;
				DiskFiles.readExactly(input, block, 0, count);
				same = CText.prefix(block, count).compare(part(bytes, at, count)) == 0;
				at += count;
			}
		} catch (_:Exception) {
			// Someone else changed the file while it was read: it is written again.
			same = false;
		}
		_ = input.close();
		lock.acquire();
		blocks.push(block);
		lock.release();
		return same;
	}

	static inline function part(bytes:Bytes, position:Int, count:Int):Bytes
		return Bytes.view(bytes, position, count);

	/** Removes the C sources of an earlier build that are not among `files`. */
	public function removeOthers(files:Array<HlcFile>):Void {
		var kept:Map<String, Bool> = [];
		for (file in files)
			kept.set(file.path, true);
		for (name in DiskFiles.readDirectory(path))
			if ((name.endsWith(".c") || name.endsWith(".h")) && !kept.exists(name))
				DiskFiles.deleteFile(path + "/" + name);
	}
}
