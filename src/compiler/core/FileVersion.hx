package compiler.core;

import compiler.core.DiskFiles;
import std.bytes.Bytes;
#if !wasm
import std.fs.FileStamp;
#end

/**
 * Reads of a file that one state of it answers: the file's stamp (`std.fs.FileStamp`), equal before and after a read, means
 * nothing wrote it meanwhile, so the read need not be repeated to compare.
 */
class FileVersion {
	/** Reads of a file a write may overlap before a reader gives up on it. */
	static inline final READ_ATTEMPTS = 4;

	/** The source at `path`, read once while nothing wrote it; a read a write overlapped is repeated a few times. */
	public static function readSource(path:String):String {
		var text = unchangedRead(path, DiskFiles.readText, READ_ATTEMPTS);
		if (text == null)
			throw new InternalError('Source changed while being read: $path');
		return text;
	}

	/**
	 * `read(path)` from a moment the file's version held still across, trying `attempts` times; null when a write overlapped
	 * every attempt. A missing file fails as `read` fails on it.
	 */
	public static function unchangedRead<T>(path:String, read:(String) -> T, attempts:Int):Null<T> {
		#if wasm
		return read(path);
		#else
		for (_ in 0...attempts) {
			var before = FileStamp.read(path), text = read(path), after = FileStamp.read(path);
			if (before != null && after != null && before.compare(after) == 0)
				return text;
		}
		return null;
		#end
	}

	/** `readSource`, with the version the file held still at while it was read. */
	public static function readVersionedSource(path:String):{text:String, version:Bytes} {
		#if wasm
		return {text: DiskFiles.readText(path), version: Bytes.alloc(0)};
		#else
		for (_ in 0...READ_ATTEMPTS) {
			var before = FileStamp.read(path), text = DiskFiles.readText(path), after = FileStamp.read(path);
			if (before != null && after != null && before.compare(after) == 0)
				return {text: text, version: before};
		}
		throw new InternalError('Source changed while being read: $path');
		#end
	}

	/**
	 * The version of the source at `path` when the file held still at it while its bytes were `text`'s, or null when they are not or a
	 * write overlapped the read: what `readVersionedSource` finds of a file that did not change, without making its text again.
	 */
	public static function versionOfText(path:String, text:String):Null<Bytes> {
		#if wasm
		return null;
		#else
		if (std.fs.FileObservation.isRecording())
			return null;
		var before = FileStamp.read(path);
		if (before == null || !holds(path, std.bytes.Bytes.overString(text)))
			return null;
		var after = FileStamp.read(path);
		return after != null && before.compare(after) == 0 ? before : null;
		#end
	}

	/** What `holds` reads a file through, one per thread, kept so that a build that reads every source again allocates none. */
	@:processWide("a scratch buffer per thread, which no read outlives")
	static final buffers = new std.thread.ThreadLocal<Null<Bytes>>();

	/** Releases the calling thread's file-verification read buffer. */
	public static function releaseThreadScratch():Void
		buffers.value = null;

	/** Whether the file at `path` holds exactly `expected`; false when it cannot be read. */
	static function holds(path:String, expected:Bytes):Bool {
		var buffer = buffers.value;
		if (buffer == null)
			buffers.value = buffer = Bytes.alloc(65536);
		scoped var file = switch std.fs.FileHandle.open(path, Read) {
			case Ok(handle): handle;
			case Err(_): return false;
		};
		var at = 0;
		while (true) {
			var count = switch file.read(buffer) {
				case Ok(read): read;
				case Err(_): return false;
			};
			if (count == 0)
				return at == expected.length;
			if (count > expected.length - at
				|| Bytes.view(expected, at, count).compare(Bytes.view(buffer, 0, count)) != 0)
				return false;
			at += count;
		}
	}
}
