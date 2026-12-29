package compiler.core;

import std.bytes.Bytes;

/** The buffers a packer lays a body out and LZ4-compresses it in (`Lz4Block.compressInto`), reused across bodies by the one thread that packs. */
@:nullSafety(Strict)
class Lz4Scratch {
	var rawBytes = Bytes.alloc(0);
	var extraBytes = Bytes.alloc(0);
	var compressedBytes = Bytes.alloc(0);

	/** Empty buffers, which grow to the largest body asked for. */
	public function new() {}

	/** A buffer of at least `size` bytes to lay a body out in. */
	public function raw(size:Int):Bytes {
		if (rawBytes.length < size)
			rawBytes = Bytes.alloc(size + (size >> 2));
		return rawBytes;
	}

	/** A second scratch buffer of at least `size` bytes (e.g. for byte-plane transposition before compression). */
	public function extra(size:Int):Bytes {
		if (extraBytes.length < size)
			extraBytes = Bytes.alloc(size + (size >> 2));
		return extraBytes;
	}

	/** A buffer of at least `size` bytes to compress into. */
	public function compressed(size:Int):Bytes {
		if (compressedBytes.length < size)
			compressedBytes = Bytes.alloc(size + (size >> 2));
		return compressedBytes;
	}
}
