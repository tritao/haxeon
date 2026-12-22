package compiler.query;

import compiler.query.QueryStore.SegmentChecksum;
import compiler.query.QueryStore.StoreUnreadable;
import haxe.io.Bytes;

/** Decoded framing metadata from a query store segment's prologue and trailer (`QueryStoreFormat.openFrame`). */
typedef SegmentFrame = {
	final header:Array<Int>;
	final sectionLengths:Array<Int>;
	final blockChecksums:Array<Int>;
	final nameCount:Int;
	final nameOffsetsAt:Int;
	final nameBlobAt:Int;
	final nameBlobLength:Int;
	final trailerAt:Int;
}

/**
 * Binary wire-format constants, prologue/trailer framing, and checksum primitives for query store segments.
 *
 * A segment is laid out as:
 * 1. Prologue (`PROLOGUE` bytes): `MAGIC`, `VERSION`, and the two-Int `SegmentChecksum` of the trailer.
 * 2. Body: sequential 32-bit aligned sections, verified lazily per `BLOCK_SIZE` (256 KiB) block on first read.
 * 3. Trailer: header Ints, section lengths, per-block body checksums, UTF-8 name table, and `trailerAt` as the final four bytes.
 */
class QueryStoreFormat {
	public static inline final MAGIC = 0x53514851; // "QHQS", little-endian
	public static inline final VERSION = 85;

	/** The prologue's size: the magic, the version and the trailer checksum's two Ints. */
	public static inline final PROLOGUE = 16;

	/** Size of each body integrity block in bytes (256 KiB): a multiple of 32 for `SegmentChecksum`. */
	public static inline final BLOCK_SHIFT = 18;

	public static inline final BLOCK_SIZE = 1 << BLOCK_SHIFT;

	/** Flags packed into each `ComputedQueryKind` memo tag word. */
	public static inline final MEMO_NEXT_SLOT = 1;

	public static inline final MEMO_SAME_REVS = 2;
	public static inline final MEMO_HAS_READS = 4;
	public static inline final MEMO_UNKNOWN_READS = 8;

	/**
	 * How a kind that keeps its keys' slots holds their table: a key for every slot, a key or none for each, what the last segment's
	 * lacks (`StoredKeys`), or the slots that hold one, each with its key.
	 */
	public static inline final KEYS_DENSE = 0;

	public static inline final KEYS_SPARSE = 1;
	public static inline final KEYS_CHANGED = 2;
	public static inline final KEYS_LISTED = 3;

	@:allow(compiler.query)
	static inline final CHECKSUM_P1 = 0x9E3779B1;
	static inline final CHECKSUM_P2 = 0x85EBCA77;
	static inline final CHECKSUM_P3 = 0xC2B2AE3D;

	/** Allocates a segment prologue with `MAGIC`, `VERSION`, and optional trailer checksum lanes. */
	@:allow(compiler.query)
	static function makePrologue(first:Int = 0, second:Int = 0):Bytes {
		var prologue = Bytes.alloc(PROLOGUE);
		prologue.setInt32(0, MAGIC);
		prologue.setInt32(4, VERSION);
		prologue.setInt32(8, first);
		prologue.setInt32(12, second);
		return prologue;
	}

	/**
	 * Encodes the trailer of a segment: the header's Ints, the section lengths, the per-block body checksums, the FlatBuffers-style
	 * name table (count, `count + 1` packed `Int32` offsets into a contiguous UTF-8 byte blob, and the blob), and `trailerAt` as the
	 * final four bytes.
	 */
	@:allow(compiler.query)
	static function encodeTrailer(header:Array<Int>, sectionLengths:Array<Int>, blockChecksums:Array<Int>,
			names:Array<String>, trailerAt:Int):Bytes {
		var blobSize = 0;
		#if haxeon
		for (name in names)
			blobSize += name.byteLength();
		#else
		var encoded = [for (name in names) Bytes.ofString(name)];
		for (name in encoded)
			blobSize += name.length;
		#end
		var size = 4 * (6 + header.length + sectionLengths.length + blockChecksums.length + names.length) + blobSize;
		var result = Bytes.alloc(size), at = 0;
		function put(value:Int):Void {
			result.setInt32(at, value);
			at += 4;
		}
		put(header.length);
		for (value in header)
			put(value);
		put(sectionLengths.length);
		for (value in sectionLengths)
			put(value);
		put(blockChecksums.length);
		for (value in blockChecksums)
			put(value);
		put(names.length);
		// Fill the offsets and the blob together, keeping the final word for trailerAt.
		var blobAt = size - 4 - blobSize;
		var offset = 0;
		put(0);
		#if haxeon
		for (name in names) {
			portable.io.Utf8.write(result, blobAt + offset, name);
			offset += name.byteLength();
			put(offset);
		}
		#else
		for (name in encoded) {
			result.blit(blobAt + offset, name, 0, name.length);
			offset += name.length;
			put(offset);
		}
		#end
		at = blobAt + blobSize;
		put(trailerAt);
		return result;
	}

	/**
	 * Validates the prologue and trailer of `bytes` and returns the decoded segment frame, or null when `bytes` are not a store
	 * of this version. Throws `StoreUnreadable` when the segment is damaged or cut short. Body blocks are verified lazily on first
	 * read.
	 */
	@:allow(compiler.query)
	static function openFrame(bytes:Bytes):Null<SegmentFrame> {
		if (bytes.length < 8 || bytes.getInt32(0) != MAGIC || bytes.getInt32(4) != VERSION)
			return null;
		if (bytes.length < PROLOGUE + 4)
			throw new StoreUnreadable("a query store segment is cut short");
		var trailerEnd = bytes.length - 4, trailerAt = bytes.getInt32(trailerEnd);
		if (trailerAt < PROLOGUE || trailerAt > trailerEnd)
			throw new StoreUnreadable("a query store segment is cut short");
		var sum = SegmentChecksum.of(bytes, trailerAt);
		if (bytes.getInt32(8) != sum.first || bytes.getInt32(12) != sum.second)
			throw new StoreUnreadable("a query store segment does not match its checksum");
		var at = trailerAt;
		function next():Int {
			if (at + 4 > trailerEnd)
				throw new StoreUnreadable("a query store segment is cut short");
			var value = bytes.getInt32(at);
			at += 4;
			return value;
		}
		var headerCount = next();
		if (headerCount < 0)
			throw new StoreUnreadable("a query store segment is cut short");
		var header = [for (_ in 0...headerCount) next()];
		var sectionCount = next();
		if (sectionCount < 0)
			throw new StoreUnreadable("a query store segment is cut short");
		var sectionLengths = [for (_ in 0...sectionCount) next()];
		var bodyLength = trailerAt - PROLOGUE;
		var expectedBlocks = bodyLength == 0 ? 0 : ((bodyLength - 1) >> BLOCK_SHIFT) + 1;
		var blockChecksumCount = next();
		if (blockChecksumCount != expectedBlocks * 2)
			throw new StoreUnreadable("a query store segment has an invalid block checksum table");
		var blockChecksums = [for (_ in 0...blockChecksumCount) next()];
		var nameCount = next();
		if (nameCount < 0)
			throw new StoreUnreadable("a query store segment is cut short");
		var nameOffsetsAt = at;
		var remaining = trailerEnd - nameOffsetsAt;
		if (remaining < 4 || nameCount > ((remaining - 4) >> 2))
			throw new StoreUnreadable("a query store segment is cut short");
		var nameBlobAt = nameOffsetsAt + (nameCount + 1) * 4;
		var nameBlobLength = trailerEnd - nameBlobAt;
		if (bytes.getInt32(nameOffsetsAt) != 0 || bytes.getInt32(nameOffsetsAt + (nameCount << 2)) != nameBlobLength)
			throw new StoreUnreadable("a query store segment has an invalid name table");
		return {
			header: header,
			sectionLengths: sectionLengths,
			blockChecksums: blockChecksums,
			nameCount: nameCount,
			nameOffsetsAt: nameOffsetsAt,
			nameBlobAt: nameBlobAt,
			nameBlobLength: nameBlobLength,
			trailerAt: trailerAt
		};
	}

	/** Verifies integrity block `block` of `source` against `blockChecksums`, throwing `StoreUnreadable` on mismatch. */
	@:allow(compiler.query)
	static function verifyBlock(source:Bytes, hasher:SegmentChecksum, blockChecksums:Array<Int>, start:Int, end:Int,
			block:Int):Void {
		var blockStart = start + (block << BLOCK_SHIFT);
		var blockLength = end - blockStart;
		if (blockLength > BLOCK_SIZE)
			blockLength = BLOCK_SIZE;
		hasher.reset();
		hasher.add(source, blockStart, blockLength);
		var lanes = hasher.finish();
		if (lanes.first != blockChecksums[block * 2] || lanes.second != blockChecksums[block * 2 + 1])
			throw new StoreUnreadable("a query store segment block does not match its checksum");
	}

	#if hl
	static final nativeChecksumFile:(String, Bytes) -> Bool = portable.StoreNatives.checksumFile;
	static final nativeChecksumRounds:(Bytes, Bytes, Int, Int) -> Void = portable.StoreNatives.checksumRounds;
	static final nativeChecksumEnd:(Bytes, Bytes, Int, Int, Bytes) -> Void = portable.StoreNatives.checksumEnd;
	#end

	/** The checksum of the file at `path` as `SegmentChecksum.of` gives it of the file's bytes; null when it cannot be read. */
	@:allow(compiler.query)
	static function checksumFile(path:String):Null<{first:Int, second:Int}> {
		#if hl
		var output = Bytes.alloc(8);
		if (!nativeChecksumFile(path, output))
			return null;
		return {first: output.getInt32(0), second: output.getInt32(4)};
		#else
		var bytes = try sys.io.File.getBytes(path) catch (_:haxe.Exception) null;
		return bytes == null ? null : SegmentChecksum.of(bytes, 0);
		#end
	}

	/** Runs the 8-lane multiply-rotate rounds over `length` bytes (a multiple of 32) of `bytes` from `from`. */
	@:allow(compiler.query)
	static function checksumRounds(lanes:Bytes, bytes:Bytes, from:Int, length:Int):Void {
		#if hl
		nativeChecksumRounds(lanes, bytes, from, length);
		#else
		var values = [for (lane in 0...8) lanes.getInt32(lane * 4)], index = 0;
		while (index < length) {
			for (lane in 0...8)
				values[lane] = round(values[lane], bytes.getInt32(from + index + lane * 4));
			index += 32;
		}
		for (lane in 0...8)
			lanes.setInt32(lane * 4, values[lane]);
		#end
	}

	/** Finalizes an 8-lane checksum with `held` trailing bytes in `tail` and `total` total bytes hashed. */
	@:allow(compiler.query)
	static function checksumFinish(lanes:Bytes, tail:Bytes, held:Int, total:Int):{
		first:Int,
		second:Int
	} {
		#if hl
		var output = Bytes.alloc(8);
		nativeChecksumEnd(lanes, tail, held, total, output);
		return {first: output.getInt32(0), second: output.getInt32(4)};
		#else
		var values = [for (lane in 0...8) lanes.getInt32(lane * 4)], index = 0, lane = 0;
		while (index + 4 <= held) {
			values[lane] = round(values[lane], tail.getInt32(index));
			index += 4;
			lane++;
		}
		if (index < held) {
			var word = 0, shift = 0;
			while (index < held) {
				word |= tail.get(index) << shift;
				index++;
				shift += 8;
			}
			values[lane] = round(values[lane], word);
		}
		return {first: fold(values, 0, total), second: fold(values, 4, total)};
		#end
	}

	#if !hl
	static inline function rotl(value:Int, bits:Int):Int
		return (value << bits) | (value >>> (32 - bits));

	static function round(lane:Int, word:Int):Int {
		var mixed:haxe.Int32 = word;
		mixed *= CHECKSUM_P2;
		mixed += lane;
		var rotated:haxe.Int32 = rotl(mixed, 13);
		rotated *= CHECKSUM_P1;
		return rotated;
	}

	static function fold(lanes:Array<Int>, at:Int, length:Int):Int {
		var value:haxe.Int32 = rotl(lanes[at], 1) + rotl(lanes[at + 1], 7) + rotl(lanes[at + 2],
			12) + rotl(lanes[at + 3], 18);
		value ^= length;
		value ^= value >>> 15;
		value *= CHECKSUM_P2;
		value ^= value >>> 13;
		value *= CHECKSUM_P3;
		value ^= value >>> 16;
		return value;
	}
	#end
}

/** Computes per-block `SegmentChecksum` pairs over a stream of body bytes without seeking or buffering the body. */
class BlockChecksum {
	final sum = new SegmentChecksum();
	final checksums:Array<Int> = [];
	var inBlock = 0;

	@:allow(compiler.query)
	function new() {}

	@:allow(compiler.query)
	function add(bytes:Bytes, from:Int, length:Int):Void {
		while (length > 0) {
			var room = QueryStoreFormat.BLOCK_SIZE - inBlock;
			var take = length < room ? length : room;
			sum.add(bytes, from, take);
			from += take;
			length -= take;
			inBlock += take;
			if (inBlock == QueryStoreFormat.BLOCK_SIZE) {
				var lanes = sum.finish();
				checksums.push(lanes.first);
				checksums.push(lanes.second);
				sum.reset();
				inBlock = 0;
			}
		}
	}

	@:allow(compiler.query)
	function finish():Array<Int> {
		if (inBlock > 0) {
			var lanes = sum.finish();
			checksums.push(lanes.first);
			checksums.push(lanes.second);
			sum.reset();
			inBlock = 0;
		}
		return checksums;
	}
}
