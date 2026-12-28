package compiler.backend.c;

import haxe.io.Bytes;
import sys.FileSystem;
import sys.io.File;
import sys.thread.Mutex;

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
		FileSystem.createDirectory(path);
	}

	/** Makes the file `name` hold the first `length` bytes of `bytes`; whether it did not already. */
	public function write(name:String, bytes:Bytes, length:Int):Bool {
		var file = path + "/" + name;
		if (FileSystem.exists(file) && FileSystem.stat(file).size == length && holds(file, bytes, length))
			return false;
		var output = File.write(file, true);
		try {
			output.writeFullBytes(bytes, 0, length);
		} catch (error:haxe.Exception) {
			output.close();
			throw error;
		}
		output.close();
		return true;
	}

	/** Whether the file `file` of `length` bytes holds those of `bytes`, compared a block at a time. */
	function holds(file:String, bytes:Bytes, length:Int):Bool {
		lock.acquire();
		var spare = blocks.pop();
		lock.release();
		var block = spare ?? Bytes.alloc(COMPARED_BYTES),
			input = File.read(file, true),
			at = 0,
			same = true;
		try {
			while (same && at < length) {
				var count = length - at < block.length ? length - at : block.length;
				input.readFullBytes(block, 0, count);
				same = CText.prefix(block, count).compare(part(bytes, at, count)) == 0;
				at += count;
			}
		} catch (_:haxe.Exception) {
			// Someone else changed the file while it was read: it is written again.
			same = false;
		}
		input.close();
		lock.acquire();
		blocks.push(block);
		lock.release();
		return same;
	}

	static inline function part(bytes:Bytes, position:Int, count:Int):Bytes
		return #if haxeon Bytes.view(bytes, position, count) #else bytes.sub(position, count) #end;

	/** Removes the C sources of an earlier build that are not among `files`. */
	public function removeOthers(files:Array<HlcFile>):Void {
		var kept:Map<String, Bool> = [];
		for (file in files)
			kept.set(file.path, true);
		for (name in FileSystem.readDirectory(path))
			if ((StringTools.endsWith(name, ".c") || StringTools.endsWith(name, ".h")) && !kept.exists(name))
				FileSystem.deleteFile(path + "/" + name);
	}
}
