package compiler.backend.c;

import compiler.core.InternalError;
import std.bytes.Bytes;

/**
 * One generated C file: its path in the output directory, its size and digest, and its text, which a file that was written
 * as it was made (`HlcDirectory`) no longer holds.
 */
class HlcFile {
	public final path:String;

	/** The text in UTF-8, or null for a file already in the output directory. */
	public final bytes:Null<Bytes>;

	/** Whether writing it changed what the output directory held. */
	public final changed:Bool;

	/** The SHA-256 of the text in hexadecimal, computed when first asked for unless it was known. */
	public var digest(get, never):String;

	/** The text. */
	public var content(get, never):String;

	var knownDigest:Null<String>;

	function new(path:String, bytes:Null<Bytes>, digest:Null<String>, changed:Bool) {
		this.path = path;
		this.bytes = bytes;
		this.knownDigest = digest;
		this.changed = changed;
	}

	/** The file `path` whose text is `bytes`, which nothing changes afterwards. */
	public static function ofBytes(path:String, bytes:Bytes):HlcFile
		return new HlcFile(path, bytes, null, false);

	/** The file `path` whose text is `text`. */
	public static function ofString(path:String, text:String):HlcFile
		return ofBytes(path, Bytes.ofString(text));

	/**
	 * The file `path` whose text is now `text`, a buffer that is reused: written to `directory` when there is one, else copied,
	 * but `previous`, the last build's file of that path, when it holds the same text: it keeps its digest.
	 */
	public static function of(path:String, text:CText, directory:Null<HlcDirectory>, ?previous:HlcFile):HlcFile {
		if (directory == null) {
			var bytes = previous == null ? null : previous.bytes;
			return previous != null && bytes != null && bytes.length == text.length
				&& CText.prefix(text.storage(), text.length).compare(bytes) == 0
				? previous : ofBytes(path, text.copy());
		}
		var changed = directory.write(path, text.storage(), text.length);
		return new HlcFile(path, null, text.digest(), changed);
	}

	/** The text's bytes; an error for a file that was written as it was made. */
	public function held():Bytes
		return bytes ?? throw new InternalError('C file $path was written as it was made and is not held');

	function get_digest():String {
		var known = knownDigest;
		if (known == null)
			known = knownDigest = std.crypto.Sha256.digest(held()).toHex();
		return known;
	}

	function get_content():String {
		var held = held();
		return held.getString(0, held.length);
	}

	/** Whether `other` has the same path and text. */
	public function same(other:HlcFile):Bool {
		if (path != other.path)
			return false;
		var left = bytes, right = other.bytes;
		return left != null && right != null
			? left.length == right.length && left.compare(right) == 0 : digest == other.digest;
	}
}
