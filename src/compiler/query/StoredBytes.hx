package compiler.query;

import compiler.core.InternalError;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import compiler.query.QueryStore.SegmentChecksum;
import std.bytes.Bytes;

/** One segment's part of the bytes: how much of the earlier value's start and end it keeps, and where what it has between is. */
private typedef StoredPatch = {
	final reader:QueryStoreReader;
	final kept:Int;
	final keptEnd:Int;
	final at:Int;
}

/** `length` bytes of `bytes` from `from`. */
private typedef BytesPiece = {
	final bytes:Bytes;
	final from:Int;
	final length:Int;
}

/**
 * A large encoded value an edit changes little of, such as a program's tables: a segment after the first writes the bytes between
 * the start and the end it shares with the value the segment before holds.
 */
class StoredBytes {
	/** What the loaded segments wrote, from the last one that holds the value whole; empty once this process wrote the value. */
	var loaded:Array<StoredPatch> = [];

	/** The checksum of the value this process wrote last; null when it wrote none. */
	var wrote:Null<{first:Int, second:Int}> = null;

	public function new() {}

	/**
	 * Writes `value`: whole, or for a `delta` as what changed since the last segment. The value that segment holds is read from the
	 * loaded store, or, once this process wrote it, encoded again by `again` rather than kept; one that encodes otherwise now is no
	 * base, and `value` is written whole.
	 */
	public function write(output:QueryStoreWriter, value:Bytes, delta:Bool, again:() -> Null<Bytes>):Void {
		var before:Null<Bytes> = null, wrote = this.wrote;
		if (delta && loaded.length > 0)
			before = bytes();
		else if (delta && wrote != null) {
			before = again();
			if (before != null && !sameSum(SegmentChecksum.of(before, 0), wrote))
				before = null;
		}
		var kept = 0, keptEnd = 0;
		if (before != null) {
			var shared = before.length < value.length ? before.length : value.length;
			while (kept + 4 <= shared && before.getInt32(kept) == value.getInt32(kept))
				kept += 4;
			while (kept < shared && before.get(kept) == value.get(kept))
				kept++;
			while (keptEnd < shared - kept
				&& before.get(before.length - 1 - keptEnd) == value.get(value.length - 1 - keptEnd))
				keptEnd++;
		}
		output.int(kept);
		output.int(keptEnd);
		output.bytes(value.sub(kept, value.length - kept - keptEnd));
		loaded = [];
		this.wrote = SegmentChecksum.of(value, 0);
	}

	static inline function sameSum(left:{first:Int, second:Int}, right:{first:Int, second:Int}):Bool
		return left.first == right.first && left.second == right.second;

	/** Takes what a segment being loaded wrote, reading none of it yet. */
	public function load(input:QueryStoreReader):Void {
		var kept = input.count(), keptEnd = input.count();
		if (kept == 0 && keptEnd == 0)
			loaded = [];
		else if (loaded.length == 0)
			throw new InternalError("a query store segment changes a value no segment holds");
		loaded.push({
			reader: input,
			kept: kept,
			keptEnd: keptEnd,
			at: input.tell()
		});
		input.skipBytes();
	}

	/** The value the loaded segments hold. */
	public function bytes():Bytes {
		var pieces:Array<BytesPiece> = [], length = 0;
		for (patch in loaded) {
			var input = patch.reader, position = input.tell();
			input.seek(patch.at);
			var between = input.bytes();
			input.seek(position);
			if (patch.kept + patch.keptEnd > length)
				throw new InternalError("a query store segment keeps more of a value than there is");
			var next:Array<BytesPiece> = [];
			take(pieces, 0, patch.kept, next);
			next.push({bytes: between, from: 0, length: between.length});
			take(pieces, length - patch.keptEnd, patch.keptEnd, next);
			pieces = next;
			length = patch.kept + between.length + patch.keptEnd;
		}
		if (pieces.length == 1)
			return pieces[0].bytes;
		var value = Bytes.alloc(length), at = 0;
		for (piece in pieces) {
			value.blit(at, piece.bytes, piece.from, piece.length);
			at += piece.length;
		}
		return value;
	}

	/** Adds to `result` the pieces of `pieces` that make the `length` bytes from `from`. */
	static function take(pieces:Array<BytesPiece>, from:Int, length:Int, result:Array<BytesPiece>):Void {
		var at = 0, end = from + length;
		for (piece in pieces) {
			var first = from > at ? from : at, last = at + piece.length < end ? at + piece.length : end;
			if (first < last)
				result.push({bytes: piece.bytes, from: piece.from + first - at, length: last - first});
			at += piece.length;
		}
	}
}
