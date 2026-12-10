package compiler.query;

import compiler.core.InternalError;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;
import haxe.io.Bytes;

/**
 * How a kind's keys, dense ids of one process, are written to a store and found again in another (ADR 0025 decision 3): `write`
 * writes what a key denotes, never its id, and `read` gives the key it denotes in this process (giving it an id when it has none),
 * or -1 when it denotes nothing any more, whose memos are then dropped.
 */
class QueryKeyIdentity {
	public final write:(Int, QueryStoreWriter) -> Void;
	public final read:QueryStoreReader->Int;

	public function new(@:escaping write:(Int, QueryStoreWriter) -> Void, @:escaping read:QueryStoreReader->Int) {
		this.write = write;
		this.read = read;
	}

	/** Keys written as names: `nameOf` gives a key's name, `keyOf` the key a name denotes, asked once per name and segment. */
	public static function byName(@:escaping nameOf:Int->String, @:escaping keyOf:String->Int):QueryKeyIdentity {
		var names = new QueryNames(keyOf);
		return byNames(nameOf, names);
	}

	/**
	 * For a kind that is persisted but whose keys no memo of another kind reads (a single memo, or one it writes and loads by its own
	 * means): a key is written as no name, and a read of one found in a store denotes no key (-1).
	 */
	public static function unnamed():QueryKeyIdentity
		return byName(_ -> "", _ -> -1);

	/** Keys written as names that `names` resolves, which other kinds whose keys are the same names share. */
	public static function byNames(@:escaping nameOf:Int->String, names:QueryNames):QueryKeyIdentity
		return new QueryKeyIdentity((key, output) -> output.writeNamed(names, key, nameOf),
			input -> input.named(names));
}

/**
 * What names denote in this process (`QueryStoreReader.named`): a store's reader asks once per name, however many keys of however
 * many kinds name it. `idOf` gives the same id for the same name while a store loads.
 */
class QueryNames {
	final idOf:String->Int;

	public function new(@:escaping idOf:String->Int)
		this.idOf = idOf;

	@:allow(compiler.query)
	inline function resolve(name:String):Int
		return idOf(name);
}

/**
 * How a kind's values are written to a store and read back (ADR 0025 decision 4, the Value policy). Each is given the memo's slot
 * in this process, so the kind's owner writes and reads what it keeps by slot beside the value; a memo read for a key this process
 * no longer has gets -1.
 */
class QueryValueCodec<V> {
	public final write:(V, Int, QueryStoreWriter) -> Void;
	public final read:(QueryStoreReader, Int) -> V;

	public function new(@:escaping write:(V, Int, QueryStoreWriter) -> Void,
			@:escaping read:(QueryStoreReader, Int) -> V) {
		this.write = write;
		this.read = read;
	}
}

/** Where a streamed segment goes (`QueryStoreWriter.streaming`): bytes appended in order, never patched except its prologue checksum. */
interface QueryStoreOutput {
	function append(bytes:Bytes, from:Int, length:Int):Void;
	function setChecksum(first:Int, second:Int):Void;
}

/**
 * Writes a store: Ints, floats, names and keys into the body, every name and key once into the file's name table. The file is
 * its prologue (the magic, the version, and the checksum of what follows it, `SegmentChecksum`), the body, what the kinds wrote,
 * each kind in a section of its own, then the trailer: the header's Ints, the section lengths, the name table, and where the
 * trailer starts as the final four bytes. Nothing in the body is patched after it is written, so a streamed segment can compute
 * its checksum in one pass as chunks are appended (`streaming`). The body is kept in chunks, which the segment writes one after
 * the other (`QueryStoreSegment`), or each written to the output as it fills (`streaming`): a store written whole is the size of
 * the database, and is neither grown by copies nor copied again into one buffer, and a streamed one is not held at all.
 */
class QueryStoreWriter {
	public static inline final MAGIC = 0x53514851; // "QHQS", little-endian
	public static inline final VERSION = 26;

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

	static inline final FIRST_CHUNK = 1 << 16;
	static inline final LARGEST_CHUNK = 1 << 22;

	/** The chunk being written; null for a writer that only digests (`digesting`). */
	var body:Null<Bytes>;

	/** How much of `body` is written. */
	var length = 0;

	/** The chunks before `body`, how much of each is written, and where each starts in the body. */
	final chunks:Array<Bytes> = [];

	final chunkLengths:Array<Int> = [];
	final chunkStarts:Array<Int> = [];

	/** The size of the next chunk. */
	var chunkSize = FIRST_CHUNK;

	/** How many bytes the chunks before `body` hold. */
	var flushed = 0;

	final nameIds:Map<String, Int> = [];
	final names:Array<String> = [];

	/** By `QueryNames`, the name-table index + 1 of each key already written (`writeNamed`); 0 until written. */
	final written = new haxe.ds.ObjectMap<QueryNames, Array<Int>>();

	/** Each section's start offset in the body and its byte length once ended (`beginSection`, `endSection`), written in the trailer. */
	final sectionStarts:Array<Int> = [];

	final sectionLengths:Array<Int> = [];

	/** The digest of what was written since `startDigest`, texts by their characters: null when none is being taken. */
	var running:Null<WideDigest> = null;

	/** Where each chunk goes once full, when the segment is streamed (`streaming`): its chunks are not kept. */
	final output:Null<QueryStoreOutput>;

	/** Incremental per-block checksums of the body when streaming; null otherwise. */
	final blockChecksum:Null<BlockChecksum>;

	@:allow(compiler.query)
	function new(keepsBytes = true, ?output:QueryStoreOutput) {
		body = keepsBytes ? nextChunkOf(FIRST_CHUNK) : null;
		this.output = output;
		blockChecksum = output != null ? new BlockChecksum() : null;
		if (output != null) {
			// The trailer checksum is written once known (`finishStream`).
			var prologue = Bytes.alloc(PROLOGUE);
			prologue.setInt32(0, MAGIC);
			prologue.setInt32(4, VERSION);
			output.append(prologue, 0, PROLOGUE);
		}
	}

	/** A writer that writes its segment to `output` as it goes, and its trailer and prologue at the end (`finishStream`). */
	@:allow(compiler.query)
	static function streaming(output:QueryStoreOutput):QueryStoreWriter
		return new QueryStoreWriter(true, output);

	/** A writer that keeps nothing of what is written but its digest (`takeDigest`), to tell whether two writes write the same. */
	public static function digesting():QueryStoreWriter {
		var writer = new QueryStoreWriter(false);
		writer.startDigest();
		return writer;
	}

	/**
	 * Starts digesting what is written: the same values give the same digest in any segment, whatever ids its name table gives
	 * their texts.
	 */
	public function startDigest():Void
		running = new WideDigest();

	/** The digest of what was written since `startDigest`, which ends. */
	public function takeDigest():WideDigest {
		var digest = running;
		if (digest == null)
			throw new InternalError("a query store digest taken without one started");
		running = null;
		digest.finish();
		return digest;
	}

	public inline function int(value:Int):Void {
		var digest = running;
		if (digest != null)
			digest.int(value);
		raw(value);
	}

	/** Writes `value` to the body, digesting nothing: every write is a whole number of Ints, so one never straddles two chunks. */
	inline function raw(value:Int):Void {
		var held = body;
		if (held != null) {
			if (length == held.length)
				held = startChunk(0);
			held.setInt32(length, value);
			length += 4;
		}
	}

	/** How many of something follow: never negative. */
	public inline function count(value:Int):Void {
		if (value < 0)
			throw new InternalError("a negative count written to a query store");
		int(value);
	}

	public inline function flag(value:Bool):Void
		int(value ? 1 : 0);

	/**
	 * A number that means the same in every process: a revision, a digest's lane, a tag. An id one process gives (a fact's, a
	 * symbol's, a declaration's) is not one: it is written by its identity (`key`, `text`).
	 */
	public inline function scalar(value:Int):Void
		int(value);

	/** `count` Ints of `values` from `from`. */
	public function ints(values:Array<Int>, from:Int, count:Int):Void {
		var digest = running;
		if (digest != null)
			for (index in from...from + count)
				digest.int(values[index]);
		var held = body;
		if (held == null || count <= 0)
			return;
		var index = from, end = from + count, at = length, cap = held.length;
		while (index < end) {
			if (at == cap) {
				length = at;
				held = startChunk(0);
				at = length;
				cap = held.length;
			}
			var room = (cap - at) >> 2, take = end - index;
			if (take > room)
				take = room;
			for (i in 0...take) {
				held.setInt32(at, values[index + i]);
				at += 4;
			}
			index += take;
		}
		length = at;
	}

	/** A float, as its two little-endian words: the bytes `Bytes.setDouble` writes. */
	public function float(value:Float):Void {
		var bits = haxe.io.FPHelper.doubleToI64(value), digest = running;
		if (digest != null) {
			digest.int(bits.low);
			digest.int(bits.high);
		}
		raw(bits.low);
		raw(bits.high);
	}

	/** Text a kind writes, such as a string in a value: an index into the name table. */
	public function text(value:String):Void {
		var digest = running;
		if (digest != null)
			digest.string(value);
		if (body != null)
			raw(nameId(value));
	}

	/** Writes the name of `key` in `names`, resolving `nameOf` and the name table once per key in this segment. */
	public function writeNamed(names:QueryNames, key:Int, nameOf:Int->String):Void {
		var digest = running;
		if (digest != null)
			digest.string(nameOf(key));
		if (body == null)
			return;
		if (key < 0) {
			raw(nameId(nameOf(key)));
			return;
		}
		var ids = written.get(names);
		if (ids == null) {
			ids = [];
			written.set(names, ids);
		}
		var known = key < ids.length ? ids[key] : 0;
		if (known != 0) {
			raw(known - 1);
			return;
		}
		var id = nameId(nameOf(key));
		if (key >= ids.length) {
			var old = ids.length;
			ids.resize(key + 1);
			for (i in old...key)
				ids[i] = 0;
		}
		ids[key] = id + 1;
		raw(id);
	}

	/** Bytes a kind or table writes as they are, such as an encoding of its own: their length, then them, padded to four. */
	public function bytes(value:Bytes):Void {
		var digest = running;
		if (digest != null)
			digest.bytes(value);
		var held = body;
		if (held == null)
			return;
		raw(value.length);
		var from = 0, padded = (value.length + 3) & ~3;
		while (from < padded) {
			held = body;
			if (held == null)
				return;
			if (length == held.length)
				held = startChunk(0);
			var piece = padded - from < held.length - length ? padded - from : held.length - length,
				copied = value.length - from < piece ? value.length - from : piece;
			if (copied > 0)
				held.blit(length, value, from, copied);
			if (copied < piece)
				held.fill(length + copied, piece - copied, 0);
			length += piece;
			from += piece;
		}
	}

	/**
	 * Bytes a table lays out itself, as `bytes` writes them: their length, then `length` bytes, a multiple of four, which `write`
	 * puts in the buffer it is given from the position it is given, every byte of them. They are laid out where they are kept, not
	 * copied there.
	 */
	public function laidOut(length:Int, write:(Bytes, Int) -> Void):Void {
		if (length < 0 || length & 3 != 0)
			throw new InternalError("bytes laid out in a query store are not whole Ints");
		var held = body;
		if (held == null || running != null) {
			var apart = Bytes.alloc(length);
			write(apart, 0);
			bytes(apart);
			return;
		}
		raw(length);
		held = body;
		if (held == null)
			return;
		if (held.length - this.length < length)
			held = startChunk(length);
		write(held, this.length);
		this.length += length;
	}

	/**
	 * Starts a section whose length is recorded in the trailer once it ends (`endSection`); writes the section's index and returns
	 * it. A reader can step over a section without reading it (`QueryStoreReader.skipSection`).
	 */
	public function beginSection():Int {
		if (body == null)
			return -1;
		var index = sectionLengths.length;
		raw(index);
		sectionStarts.push(flushed + length);
		sectionLengths.push(0);
		return index;
	}

	public function endSection(index:Int):Void {
		if (body == null || index < 0)
			return;
		sectionLengths[index] = flushed + length - sectionStarts[index];
	}

	/** The segment of what was written, with `header` before the section lengths and name table. */
	@:allow(compiler.query)
	function finish(header:Array<Int>):QueryStoreSegment {
		var held = body;
		if (held == null)
			throw new InternalError("a query store segment finished from a writer that only digests");
		return new QueryStoreSegment(header, sectionLengths, names, chunks.concat([held]),
			chunkLengths.concat([length]),
			flushed + length);
	}

	/**
	 * Ends a streamed segment: the rest of the body and the trailer (which holds the per-block body checksums and ends with where
	 * it starts), and passes the trailer checksum to the output for the prologue.
	 */
	@:allow(compiler.query)
	function finishStream(header:Array<Int>):Void {
		var held = body, streamed = output;
		if (held == null || streamed == null)
			throw new InternalError("a query store segment streamed from a writer that keeps it or only digests");
		if (length > 0) {
			if (blockChecksum != null)
				blockChecksum.add(held, 0, length);
			streamed.append(held, 0, length);
			flushed += length;
			length = 0;
		}
		var blockChecksums = blockChecksum != null ? blockChecksum.finish() : [];
		var trailer = QueryStoreSegment.trailer(header, sectionLengths, blockChecksums, names, PROLOGUE + flushed);
		var lanes = SegmentChecksum.of(trailer, 0);
		streamed.append(trailer, 0, trailer.length);
		streamed.setChecksum(lanes.first, lanes.second);
	}

	function nameId(value:String):Int {
		var id = nameIds.get(value);
		if (id == null) {
			id = names.length;
			nameIds.set(value, id);
			names.push(value);
		}
		return id;
	}

	/**
	 * Puts the chunk being written with those before, or writes it to the output, and starts the next, of at least `room` bytes;
	 * returns it. A streamed writer writes the next chunk into the same buffer when it has the room.
	 */
	function startChunk(room:Int):Bytes {
		var held = body;
		if (held == null)
			throw new InternalError("a chunk started by a query store writer that only digests");
		var streamed = output;
		if (streamed != null) {
			if (length > 0) {
				if (blockChecksum != null)
					blockChecksum.add(held, 0, length);
				streamed.append(held, 0, length);
				flushed += length;
				length = 0;
			}
			if (held.length < room)
				body = held = nextChunkOf(room);
			return held;
		}
		chunks.push(held);
		chunkLengths.push(length);
		chunkStarts.push(flushed);
		flushed += length;
		var next = nextChunkOf(room);
		body = next;
		length = 0;
		return next;
	}

	/** A new chunk of at least `room` bytes, each larger than the one before up to a limit. */
	function nextChunkOf(room:Int):Bytes {
		var size = chunkSize;
		if (chunkSize < LARGEST_CHUNK)
			chunkSize *= 2;
		return Bytes.alloc(room > size ? room : size);
	}
}

/**
 * A segment as `QueryStoreWriter` made it, kept in memory: its prologue, the body's chunks and its trailer (the header and the name
 * table). It is written to a file piece by piece (`writeTo`), or laid out in one buffer (`bytes`) for a store kept in memory.
 */
class QueryStoreSegment {
	final prologue:Bytes;
	final pieces:Array<Bytes>;

	/** How much of each piece the segment holds. */
	final pieceLengths:Array<Int>;

	final tail:Bytes;

	/** The segment's size in bytes. */
	public final length:Int;

	@:allow(compiler.query)
	function new(header:Array<Int>, sectionLengths:Array<Int>, names:Array<String>, pieces:Array<Bytes>,
			pieceLengths:Array<Int>, bodyLength:Int) {
		var blocks = new BlockChecksum();
		for (index in 0...pieces.length)
			if (pieceLengths[index] > 0)
				blocks.add(pieces[index], 0, pieceLengths[index]);
		var blockChecksums = blocks.finish();
		var prologue = Bytes.alloc(QueryStoreWriter.PROLOGUE),
			tail = trailer(header, sectionLengths, blockChecksums, names, QueryStoreWriter.PROLOGUE + bodyLength);
		prologue.setInt32(0, QueryStoreWriter.MAGIC);
		prologue.setInt32(4, QueryStoreWriter.VERSION);
		var lanes = SegmentChecksum.of(tail, 0);
		prologue.setInt32(8, lanes.first);
		prologue.setInt32(12, lanes.second);
		this.prologue = prologue;
		this.pieces = pieces;
		this.pieceLengths = pieceLengths;
		this.tail = tail;
		length = QueryStoreWriter.PROLOGUE + bodyLength + tail.length;
	}

	/**
	 * The trailer of a segment: the header's Ints, the section lengths, the per-block body checksums, the name table (each name
	 * its size and its UTF-8 bytes), and `trailerAt` as the final four bytes.
	 */
	@:allow(compiler.query)
	static function trailer(header:Array<Int>, sectionLengths:Array<Int>, blockChecksums:Array<Int>,
			names:Array<String>, trailerAt:Int):Bytes {
		var encoded = [for (name in names) Bytes.ofString(name)],
			size = 4 * (5 + header.length + sectionLengths.length + blockChecksums.length + encoded.length);
		for (name in encoded)
			size += name.length;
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
		put(encoded.length);
		for (name in encoded) {
			put(name.length);
			result.blit(at, name, 0, name.length);
			at += name.length;
		}
		put(trailerAt);
		return result;
	}

	/** Writes the segment to `output`. */
	public function writeTo(output:haxe.io.Output):Void {
		output.writeFullBytes(prologue, 0, prologue.length);
		for (index in 0...pieces.length)
			output.writeFullBytes(pieces[index], 0, pieceLengths[index]);
		output.writeFullBytes(tail, 0, tail.length);
	}

	/** The segment in one buffer. */
	public function bytes():Bytes {
		var result = Bytes.alloc(length), at = prologue.length;
		result.blit(0, prologue, 0, prologue.length);
		for (index in 0...pieces.length) {
			result.blit(at, pieces[index], 0, pieceLengths[index]);
			at += pieceLengths[index];
		}
		result.blit(at, tail, 0, tail.length);
		return result;
	}
}

/** Reads what `QueryStoreWriter` wrote; positions are in the body. */
class QueryStoreReader {
	final source:Bytes;
	/** Where each name of the name table starts, after its size; each is made a string when first read (`decoded`). */
	final nameStarts:Array<Int>;

	final decoded:Array<Null<String>>;

	/** By `QueryNames`, what each name denotes once asked (`named`), plus two (it may be -1); 0 until then. */
	final resolved = new haxe.ds.ObjectMap<QueryNames, Array<Int>>();

	final sectionLengths:Array<Int>;
	final blockChecksums:Array<Int>;
	final blockVerified:Array<Bool>;
	final blockHasher = new SegmentChecksum();
	final start:Int;
	final end:Int;

	/** The header's Ints. */
	public final header:Array<Int>;

	var position:Int;

	/** Byte range `[verifiedStart..verifiedEnd)` in `source` of the last verified block, for fast sequential reads. */
	var verifiedStart = 0;

	var verifiedEnd = 0;

	function new(bytes:Bytes, nameStarts:Array<Int>, sectionLengths:Array<Int>, blockChecksums:Array<Int>,
			header:Array<Int>, start:Int, end:Int) {
		this.source = bytes;
		this.nameStarts = nameStarts;
		this.sectionLengths = sectionLengths;
		this.blockChecksums = blockChecksums;
		blockVerified = [for (_ in 0...(blockChecksums.length >> 1)) false];
		decoded = [for (_ in 0...nameStarts.length) null];
		this.header = header;
		this.start = start;
		this.end = end;
		position = start;
	}

	/**
	 * A reader of `bytes`, or null when they are not a store of this version: a store another build wrote is not read. Throws
	 * `StoreUnreadable` when they are one damaged or cut short. Verifies only the trailer and footer immediately; body blocks are
	 * verified on first read.
	 */
	@:allow(compiler.query)
	static function open(bytes:Bytes):Null<QueryStoreReader> {
		if (bytes.length < 8 || bytes.getInt32(0) != QueryStoreWriter.MAGIC
			|| bytes.getInt32(4) != QueryStoreWriter.VERSION)
			return null;
		if (bytes.length < QueryStoreWriter.PROLOGUE + 4)
			throw new StoreUnreadable("a query store segment is cut short");
		var trailerEnd = bytes.length - 4, trailerAt = bytes.getInt32(trailerEnd);
		if (trailerAt < QueryStoreWriter.PROLOGUE || trailerAt > trailerEnd)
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
		var bodyLength = trailerAt - QueryStoreWriter.PROLOGUE;
		var expectedBlocks = bodyLength == 0 ? 0 : ((bodyLength - 1) >> QueryStoreWriter.BLOCK_SHIFT) + 1;
		var blockChecksumCount = next();
		if (blockChecksumCount != expectedBlocks * 2)
			throw new StoreUnreadable("a query store segment has an invalid block checksum table");
		var blockChecksums = [for (_ in 0...blockChecksumCount) next()];
		var count = next(), nameStarts = [];
		if (count < 0)
			throw new StoreUnreadable("a query store segment is cut short");
		for (_ in 0...count) {
			var size = next();
			if (size < 0 || at + size > trailerEnd)
				throw new StoreUnreadable("a query store segment is cut short");
			nameStarts.push(at);
			at += size;
		}
		if (at != trailerEnd)
			throw new StoreUnreadable("a query store segment is cut short");
		return new QueryStoreReader(bytes, nameStarts, sectionLengths, blockChecksums, header,
			QueryStoreWriter.PROLOGUE, trailerAt);
	}

	inline function ensureVerified(from:Int, length:Int):Void {
		if (length > 0 && (from < verifiedStart || from + length > verifiedEnd))
			verifyRange(from, length);
	}

	function verifyRange(from:Int, length:Int):Void {
		var firstBlock = (from - start) >> QueryStoreWriter.BLOCK_SHIFT;
		var lastBlock = (from + length - 1 - start) >> QueryStoreWriter.BLOCK_SHIFT;
		for (block in firstBlock...lastBlock + 1)
			if (!blockVerified[block])
				verifyBlock(block);
		verifiedStart = start + (lastBlock << QueryStoreWriter.BLOCK_SHIFT);
		var blockEnd = verifiedStart + QueryStoreWriter.BLOCK_SIZE;
		verifiedEnd = blockEnd < end ? blockEnd : end;
	}

	function verifyBlock(block:Int):Void {
		var blockStart = start + (block << QueryStoreWriter.BLOCK_SHIFT);
		var blockLength = end - blockStart;
		if (blockLength > QueryStoreWriter.BLOCK_SIZE)
			blockLength = QueryStoreWriter.BLOCK_SIZE;
		blockHasher.reset();
		blockHasher.add(source, blockStart, blockLength);
		var lanes = blockHasher.finish();
		if (lanes.first != blockChecksums[block * 2] || lanes.second != blockChecksums[block * 2 + 1])
			throw new StoreUnreadable("a query store segment block does not match its checksum");
		blockVerified[block] = true;
	}

	public inline function int():Int {
		if (position + 4 > end)
			throw new InternalError("truncated query store");
		ensureVerified(position, 4);
		var value = source.getInt32(position);
		position += 4;
		return value;
	}

	public function count():Int {
		var value = int();
		if (value < 0)
			throw new InternalError("invalid count in query store");
		return value;
	}

	public inline function flag():Bool
		return int() != 0;

	public inline function scalar():Int
		return int();

	public inline function float():Float {
		if (position + 8 > end)
			throw new InternalError("truncated query store");
		ensureVerified(position, 8);
		var value = source.getDouble(position);
		position += 8;
		return value;
	}

	public inline function text():String
		return name(nameIndex());

	/** What the name read next denotes to `names`, asked of it once per name in this segment. */
	public function named(names:QueryNames):Int {
		var index = nameIndex(), ids = resolved.get(names);
		if (ids == null) {
			ids = [for (_ in 0...nameStarts.length) 0];
			resolved.set(names, ids);
		}
		var known = ids[index];
		if (known != 0)
			return known - 2;
		var id = names.resolve(name(index));
		ids[index] = id + 2;
		return id;
	}

	/** Name `index` of the name table, made a string the first time. */
	function name(index:Int):String {
		var known = decoded[index];
		if (known != null)
			return known;
		var at = nameStarts[index], made = source.getString(at, source.getInt32(at - 4));
		decoded[index] = made;
		return made;
	}

	/** Bytes written by `QueryStoreWriter.bytes`, copied out of the store. */
	public function bytes():Bytes {
		var size = int();
		if (size < 0 || position + size > end)
			throw new InternalError("truncated query store");
		ensureVerified(position, size);
		var value = source.sub(position, size);
		position += (size + 3) & ~3;
		return value;
	}

	/**
	 * Bytes written by `QueryStoreWriter.bytes`, where they lie in the store, for bytes read long after the load: a view, which
	 * keeps the segment, compiled by Haxeon, where a segment is mapped (`QueryStoreFiles.segment`); a copy otherwise.
	 */
	public function bytesInPlace():Bytes {
		#if haxeon
		var size = int();
		if (size < 0 || position + size > end)
			throw new InternalError("truncated query store");
		ensureVerified(position, size);
		var value = Bytes.view(source, position, size);
		position += (size + 3) & ~3;
		return value;
		#else
		return bytes();
		#end
	}

	inline function nameIndex():Int {
		var index = int();
		if (index < 0 || index >= nameStarts.length)
			throw new InternalError("invalid name in query store");
		return index;
	}

	/** The byte length of the section starting here (`QueryStoreWriter.beginSection`). */
	public function sectionLength():Int {
		var index = int();
		if (index < 0 || index >= sectionLengths.length)
			throw new InternalError("invalid section in query store");
		var length = sectionLengths[index];
		if (length < 0)
			throw new InternalError("invalid section in query store");
		return length;
	}

	/** Steps over a section (`QueryStoreWriter.beginSection`), and returns where it starts. */
	public function skipSection():Int {
		var length = sectionLength(), start = tell();
		seek(start + length);
		return start;
	}

	/** Where the reader is, which `seek` returns to: a kind reads its memos after every kind's keys (`QueryKindBase.loadKeys`). */
	public inline function tell():Int
		return position;

	public inline function seek(at:Int):Void
		position = at;
}

/**
 * The kinds of a store being loaded, by the index each had when it was written, so that a read written as (index, key) finds its
 * kind and key in this process (`read`). A kind the process did not register as persisted is null: what read it is dropped.
 */
class QueryStoreLoad {
	final bySaved:Array<Null<QueryKindBase>>;
	final database:Null<QueryDatabase>;
	final segment:Int;
	final keysLoaded:Null<Array<Bool>>;
	final multiSegment:Bool;

	@:allow(compiler.query.QueryDatabase)
	function new(bySaved:Array<Null<QueryKindBase>>, ?database:QueryDatabase, segment:Int = 0,
			?keysLoaded:Array<Bool>, multiSegment:Bool = false) {
		this.bySaved = bySaved;
		this.database = database;
		this.segment = segment;
		this.keysLoaded = keysLoaded;
		this.multiSegment = multiSegment;
	}

	/** The read `saved` as this process records it, or -1 when what it read is not in this process: its reader is dropped. */
	public function read(saved:Int):Int {
		var index = QueryRead.kind(saved);
		var kind = index < bySaved.length ? bySaved[index] : null;
		if (kind == null)
			return -1;
		var db = database, loaded = keysLoaded;
		if (db != null && loaded != null && (multiSegment || !loaded[kind.index]))
			db.ensureKeysLoaded(kind, segment);
		var key = kind.loadedRead(QueryRead.key(saved));
		return key < 0 ? -1 : QueryRead.of(kind.index, key);
	}
}

/** A store as a process finds it: what it is a store of and its segments, oldest first, for a new database to load. */
class StoredQueries {
	/** What the store is a store of: the compiler build and the configuration (`QueryDatabase.save`). */
	public final identity:String;

	public final segments:Array<Bytes>;

	/** Whether the load numbers the identity tables otherwise than the writer did (`CompileOptions.shiftStoreIds`). */
	public final shifted:Bool;

	/** When true, `identity` is matched as a prefix of the stored segment's identity (for `--query-store-base`). */
	public final prefixMatch:Bool;

	public function new(identity:String, segments:Array<Bytes>, shifted = false, prefixMatch = false) {
		this.identity = identity;
		this.segments = segments;
		this.shifted = shifted;
		this.prefixMatch = prefixMatch;
	}
}

/**
 * Objects a store writes once however many memos hold them, such as the functions every stage of the IR returns unchanged (ADR
 * 0025, the step 3 plan's function table). A persisted kind's codec writes such an object as its number in the store, which the
 * table gives it when a segment first holds it. A segment writes the objects it numbered in a section of its own after its kinds
 * (`QueryDatabase.save`), and a load reads the section before the segment's memos, so their codecs find the objects by number. An
 * object keeps its number for the store's later segments: a memo written later refers to an object an earlier segment holds.
 */
abstract class QueryObjectTable {
	public final name:String;

	function new(name:String)
		this.name = name;

	/** Writes the objects numbered since the last segment. */
	@:allow(compiler.query)
	abstract function save(output:QueryStoreWriter):Void;

	/** Reads a segment's objects, numbered after those of the segments before it. */
	@:allow(compiler.query)
	abstract function load(input:QueryStoreReader):Void;

	/** Numbers every object afresh, for a store written whole, which replaces the segments before it. */
	@:allow(compiler.query)
	abstract function restart():Void;

	/** Ends a load: the objects by number are no longer needed, only the numbers of the objects. */
	@:allow(compiler.query)
	abstract function finishLoad():Void;

	/** Captures any per-segment load state that a later segment's `load` would overwrite, for deferred multi-segment loads. */
	@:allow(compiler.query)
	function captureSegmentState():Dynamic
		return null;

	/** Restores per-segment load state captured by `captureSegmentState` before a kind reads that segment's memos. */
	@:allow(compiler.query)
	function restoreSegmentState(state:Dynamic):Void {}
}

/**
 * A store on disk that cannot be read: a segment damaged or cut short (its checksum says so), or one whose files went away under
 * the reader. A build then discards the store and builds without it (`compiler.tools.CompilerSession`).
 */
class StoreUnreadable extends haxe.Exception {}

/**
 * The checksum a segment holds of its bytes after it (`QueryStoreSegment`): eight lanes of 32-bit multiply-rotate rounds over
 * little-endian words, folded into two Ints. It finds a damaged or truncated segment, not a change made on purpose. It is taken
 * over pieces (`add`), as over their bytes laid end to end, so a segment written in chunks is checked without joining them. Under
 * HashLink the runtime does the rounds (`native/runtime/store.c`, which this mirrors).
 */
class SegmentChecksum {
	/** Where the checksummed bytes start: after the magic, the version and the checksum. */
	public static inline final START = 16;

	static inline final P1 = 0x9E3779B1;
	static inline final P2 = 0x85EBCA77;
	static inline final P3 = 0xC2B2AE3D;

	/** The eight lanes, as little-endian words. */
	final lanes = Bytes.alloc(32);

	/** The bytes added past the last whole round, fewer than 32. */
	final tail = Bytes.alloc(32);

	var held = 0;
	var total = 0;

	public function new()
		reset();

	/** Resets the checksum to its initial state so the same instance can hash another block. */
	public function reset():Void {
		for (lane in 0...8)
			lanes.setInt32(lane * 4, (lane + 1) * P1);
		held = 0;
		total = 0;
	}

	/** The checksum of `bytes` from `from` to its end. */
	public static function of(bytes:Bytes, from:Int):{first:Int, second:Int} {
		var sum = new SegmentChecksum();
		sum.add(bytes, from, bytes.length - from);
		return sum.finish();
	}

	/** The checksum of the file at `path` as `of` gives it of the file's bytes, read in pieces; null when it cannot be read. */
	public static function ofFile(path:String):Null<{first:Int, second:Int}> {
		#if hl
		var output = Bytes.alloc(8);
		if (!portable.StoreNatives.checksumFile(path, output))
			return null;
		return {first: output.getInt32(0), second: output.getInt32(4)};
		#else
		var bytes = try sys.io.File.getBytes(path) catch (_:haxe.Exception) null;
		return bytes == null ? null : of(bytes, 0);
		#end
	}

	/** Adds `length` bytes of `bytes` from `from`. */
	public function add(bytes:Bytes, from:Int, length:Int):Void {
		total += length;
		if (held > 0) {
			var taken = 32 - held < length ? 32 - held : length;
			tail.blit(held, bytes, from, taken);
			held += taken;
			from += taken;
			length -= taken;
			if (held < 32)
				return;
			rounds(tail, 0, 32);
			held = 0;
		}
		var whole = length & ~31;
		if (whole > 0)
			rounds(bytes, from, whole);
		if (length > whole) {
			tail.blit(0, bytes, from + whole, length - whole);
			held = length - whole;
		}
	}

	/** The checksum of what was added. */
	public function finish():{first:Int, second:Int} {
		#if hl
		var output = Bytes.alloc(8);
		portable.StoreNatives.checksumEnd(lanes, tail, held, total, output);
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

	/** The rounds over `length` bytes of `bytes` from `from`, a multiple of 32. */
	function rounds(bytes:Bytes, from:Int, length:Int):Void {
		#if hl
		portable.StoreNatives.checksumRounds(lanes, bytes, from, length);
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

	#if !hl
	static inline function rotl(value:Int, bits:Int):Int
		return (value << bits) | (value >>> (32 - bits));

	static function round(lane:Int, word:Int):Int {
		var mixed:haxe.Int32 = word;
		mixed *= P2;
		mixed += lane;
		var rotated:haxe.Int32 = rotl(mixed, 13);
		rotated *= P1;
		return rotated;
	}

	static function fold(lanes:Array<Int>, at:Int, length:Int):Int {
		var value:haxe.Int32 = rotl(lanes[at], 1) + rotl(lanes[at + 1], 7) + rotl(lanes[at + 2],
			12) + rotl(lanes[at + 3], 18);
		value ^= length;
		value ^= value >>> 15;
		value *= P2;
		value ^= value >>> 13;
		value *= P3;
		value ^= value >>> 16;
		return value;
	}
	#end
}

/** Computes per-block `SegmentChecksum` pairs over a stream of body bytes without seeking or buffering the body. */
private class BlockChecksum {
	final sum = new SegmentChecksum();
	final checksums:Array<Int> = [];
	var inBlock = 0;

	public function new() {}

	public function add(bytes:Bytes, from:Int, length:Int):Void {
		while (length > 0) {
			var room = QueryStoreWriter.BLOCK_SIZE - inBlock;
			var take = length < room ? length : room;
			sum.add(bytes, from, take);
			from += take;
			length -= take;
			inBlock += take;
			if (inBlock == QueryStoreWriter.BLOCK_SIZE) {
				var lanes = sum.finish();
				checksums.push(lanes.first);
				checksums.push(lanes.second);
				sum.reset();
				inBlock = 0;
			}
		}
	}

	public function finish():Array<Int> {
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
