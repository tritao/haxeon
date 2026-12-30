package compiler.backend.hl.incremental;

import compiler.core.InternalError;
import std.bytes.Bytes;
import std.collections.ReadonlyArray;

/**
 * The distinct requests a function made while it was lowered, by number (`HlRequestKeys`), in the order it first made them, each
 * with the answer it got. A session keeps one list for every function, so both numbers take only the bytes the list's largest
 * need: a byte with each width, then the keys, then the answers. Never changed once made.
 */
abstract HlRequestList(Bytes) {
	static inline final HEADER = 2;

	/** What an answer is stored above, so the ones that name no entry (`HlRequestAnswers.NONE`, `GONE`) are not negative. */
	static inline final BIAS = 2;

	/** The list of no requests. */
	public static final EMPTY = of([], []);

	public var length(get, never):Int;

	inline function new(bytes:Bytes)
		this = bytes;

	public static function of(keys:ReadonlyArray<Int>, answers:ReadonlyArray<Int>):HlRequestList {
		var count = keys.length, largestKey = 0, largestAnswer = 0;
		if (answers.length != count)
			throw new InternalError("a lowered function recorded requests without their answers");
		for (index in 0...count) {
			var key = keys[index], answer = answers[index] + BIAS;
			if (key < 0 || answer < 0)
				throw new InternalError('a lowered function recorded request $key with answer ${answer - BIAS}');
			if (key > largestKey)
				largestKey = key;
			if (answer > largestAnswer)
				largestAnswer = answer;
		}
		var keyWidth = widthOf(largestKey),
			answerWidth = widthOf(largestAnswer),
			made = Bytes.alloc(HEADER + count * (keyWidth + answerWidth)),
			at = HEADER;
		made.set(0, keyWidth);
		made.set(1, answerWidth);
		for (key in keys) {
			write(made, at, keyWidth, key);
			at += keyWidth;
		}
		for (answer in answers) {
			write(made, at, answerWidth, answer + BIAS);
			at += answerWidth;
		}
		return new HlRequestList(made);
	}

	inline function get_length():Int
		return Math.trunc((this.length - HEADER) / (this.get(0) + this.get(1)));

	public inline function key(index:Int):Int {
		var width = this.get(0);
		return read(this, HEADER + index * width, width);
	}

	/** The answer `key(index)` got; `count` is the list's length, which a caller going through it has. */
	public inline function answer(index:Int, count:Int):Int {
		var width = this.get(1);
		return read(this, HEADER + count * this.get(0) + index * width, width) - BIAS;
	}

	/** Whether both are one list, not only equal ones. */
	public inline function isSame(other:HlRequestList):Bool
		return this == other.bytes();

	/** Moves the list out of the heap (`ColdArena`). */
	public inline function keepCold():Void
		compiler.core.ColdArena.keep(this);

	inline function bytes():Bytes
		return this;

	static function widthOf(largest:Int):Int
		return largest < 0x100 ? 1 : largest < 0x10000 ? 2 : largest < 0x1000000 ? 3 : 4;

	static function write(target:Bytes, at:Int, width:Int, value:Int):Void
		switch width {
			case 1:
				target.set(at, value);
			case 2:
				target.setUInt16(at, value);
			case 3:
				target.setUInt16(at, value & 0xFFFF);
				target.set(at + 2, value >> 16);
			default:
				target.setInt32(at, value);
		}

	static function read(source:Bytes, at:Int, width:Int):Int
		return switch width {
			case 1: source.get(at);
			case 2: source.getUInt16(at);
			case 3: source.getUInt16(at) | (source.get(at + 2) << 16);
			default: source.getInt32(at);
		}
}
