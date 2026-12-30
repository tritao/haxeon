package compiler.ir.codec;

import compiler.core.ByteWriter;
import compiler.core.WideDigest;
import std.bytes.Bytes;
import std.bytes.Encoding;

/**
 * An output for the IR's codecs that digests what they write and keeps none of it: two values whose encodings have the same digest
 * are taken to be the same, whatever the codec writes of them. Used again after `reset`, it allocates nothing.
 */
class DigestOutput extends ByteWriter {
	final digest = new WideDigest();

	/** The bytes written since the last whole word, and how many bits they fill. */
	var word = 0;

	var filled = 0;

	public function new() {
		super();
	}

	/** Starts another value. */
	public function reset():Void {
		digest.reset();
		word = 0;
		filled = 0;
	}

	override public function writeUInt8(value:Int):Void {
		word |= (value & 0xFF) << filled;
		filled += 8;
		if (filled == 32) {
			digest.int(word);
			word = 0;
			filled = 0;
		}
	}

	override public function writeInt32(value:Int):Void {
		if (filled == 0) {
			digest.int(value);
			return;
		}
		writeUInt8(value);
		writeUInt8(value >>> 8);
		writeUInt8(value >>> 16);
		writeUInt8(value >>> 24);
	}

	override public function writeBytes(bytes:Bytes, position:Int = 0, ?length:Int):Void {
		for (index in position...position + (length ?? bytes.length - position))
			writeUInt8(bytes.get(index));
	}

	override public function writeString(value:String, encoding:Encoding = Utf8):Void {
		var bytes = Bytes.ofString(value, encoding);
		writeBytes(bytes, 0, bytes.length);
	}

	/** A text, with its length first. */
	public function text(value:String):Void {
		endWord();
		digest.string(value);
	}

	/** Ends the value, giving its digest, which holds until the next `reset`. */
	public function finish():WideDigest {
		endWord();
		digest.finish();
		return digest;
	}

	/** Pads the word under way, with how much of it was written, so what follows cannot run into it. */
	function endWord():Void {
		digest.int(filled);
		if (filled > 0) {
			digest.int(word);
			word = 0;
			filled = 0;
		}
	}
}
