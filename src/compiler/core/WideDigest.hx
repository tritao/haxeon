package compiler.core;

import compiler.core.ByteText;

/**
 * A 128-bit digest of the parts fed in, in order: MurmurHash3's x86 128-bit mixing over 32-bit words. Wide enough that two
 * values with equal digests are taken to be equal without keeping either value, as a stored print is compared with a new
 * one. Feeding allocates nothing; `finish` gives the four lanes.
 */
class WideDigest {
	static inline final C1 = 0x239B961B;
	static final C2:Int = cast 0xAB0E9789;
	static inline final C3 = 0x38B34AE5;
	static final C4:Int = cast 0xA1E38B93;

	/** The digest's first 32 bits, after `finish`. */
	public var first(default, null):Int = 0;

	/** The digest's second 32 bits, after `finish`. */
	public var second(default, null):Int = 0;

	/** The digest's third 32 bits, after `finish`. */
	public var third(default, null):Int = 0;

	/** The digest's last 32 bits, after `finish`. */
	public var fourth(default, null):Int = 0;

	var k1 = 0;
	var k2 = 0;
	var k3 = 0;
	var k4 = 0;

	/** Words fed since the last full block (0 to 3). */
	var pending = 0;

	var words = 0;

	/** Whether the lanes hold a finished digest: the next part fed starts another value, from the initial lanes. */
	var finished = false;

	/** A digest with nothing fed yet. */
	public function new() {
		reset();
	}

	/** Drops what was fed: the next part starts another value. */
	public function reset():Void {
		first = 0;
		second = 0;
		third = 0;
		fourth = 0;
		pending = 0;
		words = 0;
		finished = false;
	}

	/** Copies this digest's intermediate state into `target` without allocating, so `target.finish()` can snapshot a prefix. */
	public function copyInto(target:WideDigest):Void {
		target.first = first;
		target.second = second;
		target.third = third;
		target.fourth = fourth;
		target.k1 = k1;
		target.k2 = k2;
		target.k3 = k3;
		target.k4 = k4;
		target.pending = pending;
		target.words = words;
		target.finished = finished;
	}

	/** One 32-bit word. */
	public function int(value:Int):Void {
		if (finished)
			reset();
		words++;
		switch pending {
			case 0:
				k1 = value;
				pending = 1;
			case 1:
				k2 = value;
				pending = 2;
			case 2:
				k3 = value;
				pending = 3;
			default:
				k4 = value;
				pending = 0;
				block();
		}
	}

	/** A flag, as the word 1 or 0. */
	public inline function bool(value:Bool):Void
		int(value ? 1 : 0);

	/** A string, with its byte length first, so that consecutive strings cannot run into each other. */
	public function string(value:String):Void
		substring(value, 0, value.byteLength());

	/**
	 * The UTF-8 bytes of `value` from byte `start` to byte `end`, with their count first. Four bytes make a word; whole blocks of
	 * four words are mixed in place, which is the digest `int` gives each word in turn.
	 */
	public function substring(value:String, start:Int, end:Int):Void {
		int(end - start);
		var index = start;
		while (pending != 0 && index + 4 <= end) {
			int(word(value, index));
			index += 4;
		}
		if (index + 16 <= end) {
			var h1 = first, h2 = second, h3 = third, h4 = fourth, blocks = 0;
			while (index + 16 <= end) {
				var w1 = word(value, index),
					w2 = word(value, index + 4),
					w3 = word(value, index + 8),
					w4 = word(value, index + 12);
				h1 ^= rotate(w1 * C1, 15) * C2;
				h1 = rotate(h1, 19) + h2;
				h1 = h1 * 5 + 0x561CCD1B;
				h2 ^= rotate(w2 * C2, 16) * C3;
				h2 = rotate(h2, 17) + h3;
				h2 = h2 * 5 + 0x0BCAA747;
				h3 ^= rotate(w3 * C3, 17) * C4;
				h3 = rotate(h3, 15) + h4;
				h3 = h3 * 5 + (cast 0x96CD1C35:Int);
				h4 ^= rotate(w4 * C4, 18) * C1;
				h4 = rotate(h4, 13) + h1;
				h4 = h4 * 5 + 0x32AC3B17;
				index += 16;
				blocks++;
			}
			first = h1;
			second = h2;
			third = h3;
			fourth = h4;
			words += blocks << 2;
		}
		while (index + 4 <= end) {
			int(word(value, index));
			index += 4;
		}
		if (index < end) {
			var last = 0, shift = 0;
			while (index < end) {
				last |= ByteText.at(value, index++) << shift;
				shift += 8;
			}
			int(last);
		}
	}

	/** The four bytes of `value` from byte `at`, little-endian, as a word. */
	static inline function word(value:String, at:Int):Int
		return ByteText.at(value, at) | (ByteText.at(value, at + 1) << 8) | (ByteText.at(value, at + 2) << 16)
			| (ByteText.at(value, at + 3) << 24);

	/** The bytes of `value`, with their count first, four to a word. */
	public function bytes(value:haxe.io.Bytes):Void
		byteRange(value, 0, value.length);

	/**
	 * The bytes of `value` from `start` to `end`, with their count first, four to a word: whole blocks of four words are mixed in
	 * place, as `substring` mixes them, which is the digest `int` gives each word in turn.
	 */
	public function byteRange(value:haxe.io.Bytes, start:Int, end:Int):Void {
		int(end - start);
		var index = start;
		while (pending != 0 && index + 4 <= end) {
			int(value.getInt32(index));
			index += 4;
		}
		if (index + 16 <= end) {
			var h1 = first, h2 = second, h3 = third, h4 = fourth, blocks = 0;
			while (index + 16 <= end) {
				var w1 = value.getInt32(index),
					w2 = value.getInt32(index + 4),
					w3 = value.getInt32(index + 8),
					w4 = value.getInt32(index + 12);
				h1 ^= rotate(w1 * C1, 15) * C2;
				h1 = rotate(h1, 19) + h2;
				h1 = h1 * 5 + 0x561CCD1B;
				h2 ^= rotate(w2 * C2, 16) * C3;
				h2 = rotate(h2, 17) + h3;
				h2 = h2 * 5 + 0x0BCAA747;
				h3 ^= rotate(w3 * C3, 17) * C4;
				h3 = rotate(h3, 15) + h4;
				h3 = h3 * 5 + (cast 0x96CD1C35:Int);
				h4 ^= rotate(w4 * C4, 18) * C1;
				h4 = rotate(h4, 13) + h1;
				h4 = h4 * 5 + 0x32AC3B17;
				index += 16;
				blocks++;
			}
			first = h1;
			second = h2;
			third = h3;
			fourth = h4;
			words += blocks << 2;
		}
		while (index + 4 <= end) {
			int(value.getInt32(index));
			index += 4;
		}
		var rest = 0, shift = 0;
		while (index < end) {
			rest |= value.get(index++) << shift;
			shift += 8;
		}
		if (shift > 0)
			int(rest);
	}

	/** Another 128-bit digest, such as a part's. */
	public function digest(first:Int, second:Int, third:Int, fourth:Int):Void {
		int(first);
		int(second);
		int(third);
		int(fourth);
	}

	/** Ends the value: the lanes are then its digest, and the next part fed starts another. */
	public function finish():Void {
		if (finished)
			reset();
		var h1 = first, h2 = second, h3 = third, h4 = fourth;
		if (pending >= 3) {
			var k = rotate(k3 * C3, 17) * C4;
			h3 ^= k;
		}
		if (pending >= 2) {
			var k = rotate(k2 * C2, 16) * C3;
			h2 ^= k;
		}
		if (pending >= 1) {
			var k = rotate(k1 * C1, 15) * C2;
			h1 ^= k;
		}
		var length = words << 2;
		h1 ^= length;
		h2 ^= length;
		h3 ^= length;
		h4 ^= length;
		h1 += h2 + h3 + h4;
		h2 += h1;
		h3 += h1;
		h4 += h1;
		h1 = mix(h1);
		h2 = mix(h2);
		h3 = mix(h3);
		h4 = mix(h4);
		h1 += h2 + h3 + h4;
		h2 += h1;
		h3 += h1;
		h4 += h1;
		first = h1;
		second = h2;
		third = h3;
		fourth = h4;
		pending = 0;
		words = 0;
		finished = true;
	}

	inline function block():Void {
		var h1 = first, h2 = second, h3 = third, h4 = fourth;
		h1 ^= rotate(k1 * C1, 15) * C2;
		h1 = rotate(h1, 19) + h2;
		h1 = h1 * 5 + 0x561CCD1B;
		h2 ^= rotate(k2 * C2, 16) * C3;
		h2 = rotate(h2, 17) + h3;
		h2 = h2 * 5 + 0x0BCAA747;
		h3 ^= rotate(k3 * C3, 17) * C4;
		h3 = rotate(h3, 15) + h4;
		h3 = h3 * 5 + (cast 0x96CD1C35:Int);
		h4 ^= rotate(k4 * C4, 18) * C1;
		h4 = rotate(h4, 13) + h1;
		h4 = h4 * 5 + 0x32AC3B17;
		first = h1;
		second = h2;
		third = h3;
		fourth = h4;
	}

	static inline function rotate(value:Int, bits:Int):Int
		return (value << bits) | (value >>> (32 - bits));

	static function mix(value:Int):Int {
		value ^= value >>> 16;
		value *= (cast 0x85EBCA6B:Int);
		value ^= value >>> 13;
		value *= (cast 0xC2B2AE35:Int);
		return value ^ (value >>> 16);
	}
}
