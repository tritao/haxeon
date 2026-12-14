package compiler.core;

import haxe.io.Bytes;
import portable.FileStamp;

/**
 * Reads of a file that one state of it answers: the file's stamp (`portable.FileStamp`), equal before and after a read, means
 * nothing wrote it meanwhile, so the read need not be repeated to compare.
 */
@:nullSafety(Strict)
class FileVersion {
	/** Reads of a file a write may overlap before a reader gives up on it. */
	static inline final READ_ATTEMPTS = 4;

	/** The source at `path`, read once while nothing wrote it; a read a write overlapped is repeated a few times. */
	public static function readSource(path:String):String {
		var text = unchangedRead(path, sys.io.File.getContent, READ_ATTEMPTS);
		if (text == null)
			throw new InternalError('Source changed while being read: $path');
		return text;
	}

	/**
	 * `read(path)` from a moment the file's version held still across, trying `attempts` times; null when a write overlapped
	 * every attempt. A missing file fails as `read` fails on it.
	 */
	public static function unchangedRead<T>(path:String, read:String->T, attempts:Int):Null<T> {
		for (_ in 0...attempts) {
			var before = FileStamp.read(path), text = read(path), after = FileStamp.read(path);
			if (before != null && after != null && before.compare(after) == 0)
				return text;
		}
		return null;
	}

	/** `readSource`, with the version the file held still at while it was read. */
	public static function readVersionedSource(path:String):{text:String, version:Bytes} {
		for (_ in 0...READ_ATTEMPTS) {
			var before = FileStamp.read(path), text = sys.io.File.getContent(path), after = FileStamp.read(path);
			if (before != null && after != null && before.compare(after) == 0)
				return {text: text, version: before};
		}
		throw new InternalError('Source changed while being read: $path');
	}
}
