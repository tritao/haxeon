package compiler.ir.codec;

import compiler.core.IntColumn;
import compiler.core.InternalError;
import compiler.ir.IrColumn;
import compiler.ir.IrPosition;
import compiler.ir.IrSymbol;
import compiler.ir.IrTypeIds;
import std.bytes.Bytes;
import std.bytes.BytesReader;
import std.bytes.BytesWriter;
import std.bytes.EndOfBytes;

/**
 * The identities IR bodies name, written as tables that rows index (ADR 0025, 3): strings by their text, types by their
 * structure, symbols and source anchors by their names, positions by their fields. No id of this process is written. A body
 * that stands alone holds its own tables (`IrBodyCodec.encode`); the bodies of one file share one (`IrBodyCodec.writeShared`,
 * then `toBytes` for the table), so each identity is written once per file and read back once.
 */
@:allow(compiler.ir.codec.IrBodyCodec)
class IrIdentityWriter {
	final fingerprint:Bool;
	final stringIndices = new compiler.core.StringInterner();
	var emptyStringIndex = -1;
	var strings(get, never):Array<String>;

	inline function get_strings():Array<String>
		return stringIndices.names;
	var stringSize = 0;
	final typeIndices:IdIndices;
	final typeEnds = new IrColumn();
	final typeBytes = new BytesWriter();
	final symbolIndices:IdIndices;
	final symbols = new IrColumn();
	final anchorIndices:IdIndices;
	final anchors = new IrColumn();
	final positionIndices:IdIndices;
	// Process positions are immutable. Keep only their ids until the final table has storage.
	final positions = new IrColumn();
	final reasonStringIndices:IdIndices;

	/** A table for the bodies of one file: indexed by this process's dense ids, as it meets most of them. */
	public static function shared():IrIdentityWriter
		return new IrIdentityWriter(false, true);

	function new(fingerprint:Bool, dense:Bool) {
		this.fingerprint = fingerprint;
		typeIndices = new IdIndices(dense);
		symbolIndices = new IdIndices(dense);
		anchorIndices = new IdIndices(dense);
		positionIndices = new IdIndices(dense);
		reasonStringIndices = new IdIndices(dense);
	}

	/** The table alone, for the bodies written with it (`IrIdentityReader.of`). Ends the table. */
	public function toBytes():Bytes {
		var lengths = [for (_ in 0...IrBodyCodec.SECTIONS) 0], offsets = lengths.copy();
		measure(lengths);
		var result = Bytes.alloc(IrBodyCodec.place(lengths, offsets));
		IrBodyCodec.writeHead(result, 0, IrBodyCodec.IDENTITIES, lengths, offsets);
		fill(result, 0, offsets);
		return result;
	}

	/** Positions per independently compressed chunk in `toSplitBytes` (2048 * 44 B = 90 KB uncompressed). */
	@:allow(compiler.ir.codec)
	static inline final POSITION_CHUNK_SHIFT = 11;

	@:allow(compiler.ir.codec)
	static inline final POSITION_CHUNK_SIZE = 1 << POSITION_CHUNK_SHIFT;

	@:allow(compiler.ir.codec)
	static inline final POSITION_CHUNK_MASK = POSITION_CHUNK_SIZE - 1;

	/**
	 * Splits the identity table into header-needed sections (`STRING_ENDS`, `STRING_BYTES`, `TYPE_ENDS`, `TYPE_BYTES`, `SYMBOLS`)
	 * and chunked, independently LZ4-compressed body-only sections (`ANCHORS`, `POSITION_TABLE`) so restarted builds that decode
	 * 0 bodies decompress nothing and builds that decode a handful of bodies decompress only the touched position chunks.
	 */
	public function toSplitBytes():{header:Bytes, body:Bytes, anchorCount:Int, positionCount:Int} {
		var lengths = [for (_ in 0...IrBodyCodec.SECTIONS) 0], offsets = lengths.copy();
		lengths[IrBodyCodec.STRING_ENDS] = strings.length;
		lengths[IrBodyCodec.STRING_BYTES] = stringSize;
		lengths[IrBodyCodec.TYPE_ENDS] = typeEnds.length;
		lengths[IrBodyCodec.TYPE_BYTES] = typeBytes.length;
		lengths[IrBodyCodec.SYMBOLS] = symbols.length;
		var header = Bytes.alloc(IrBodyCodec.place(lengths, offsets));
		IrBodyCodec.writeHead(header, 0, IrBodyCodec.IDENTITIES, lengths, offsets);
		var endAt = offsets[IrBodyCodec.STRING_ENDS], textAt = offsets[IrBodyCodec.STRING_BYTES], end = 0;
		for (text in strings) {
			Bytes.setString(header, textAt + end, text);
			end += text.byteLength();
			header.setInt32(endAt, end);
			endAt += 4;
		}
		typeEnds.writeTo(header, offsets[IrBodyCodec.TYPE_ENDS]);
		symbols.writeTo(header, offsets[IrBodyCodec.SYMBOLS]);
		var types = typeBytes.toBytes();
		header.blit(offsets[IrBodyCodec.TYPE_BYTES], types, 0, types.length);

		var anchorCount = anchors.length,
			positionCount = positions.length,
			anchorRaw = Bytes.alloc(anchorCount * 4);
		anchors.writeTo(anchorRaw, 0);
		var anchorComp = compiler.core.HostCompression.available && anchorRaw.length >= 256
			? compiler.core.HostCompression.compress(anchorRaw, compiler.core.HostCompression.FAST) : null,
			anchorUncomp = anchorComp != null && anchorComp.length < anchorRaw.length ? anchorRaw.length : 0,
			anchorStored = anchorUncomp > 0 && anchorComp != null ? anchorComp : anchorRaw;

		var chunkCount = positionCount == 0 ? 0 : ((positionCount - 1) >> POSITION_CHUNK_SHIFT) + 1,
			chunkStored:Array<Bytes> = [],
			chunkUncomp:Array<Int> = [],
			maxChunkRaw = POSITION_CHUNK_SIZE * IrBodyCodec.POSITION_STRIDE * 4,
			chunkBuf = chunkCount > 0 ? Bytes.alloc(maxChunkRaw) : Bytes.alloc(0),
			compBuf = chunkCount > 0 && compiler.core.HostCompression.available
				? Bytes.alloc(compiler.core.HostCompression.maxCompressedSize(maxChunkRaw)) : null,
			chunksTotalBytes = 0;
		for (chunk in 0...chunkCount) {
			var startIdx = chunk << POSITION_CHUNK_SHIFT,
				count = positionCount - startIdx;
			if (count > POSITION_CHUNK_SIZE)
				count = POSITION_CHUNK_SIZE;
			var rawLen = count * IrBodyCodec.POSITION_STRIDE * 4;
			writePositionRange(chunkBuf, 0, startIdx, count);
			var compLen = compBuf != null && rawLen >= 256
				? compiler.core.HostCompression.compressInto(chunkBuf, rawLen, compBuf,
				compiler.core.HostCompression.FAST) : 0;
			if (compBuf != null && compLen > 0 && compLen < rawLen) {
				chunkUncomp.push(rawLen);
				chunkStored.push(compBuf.sub(0, compLen));
				chunksTotalBytes += compLen;
			} else {
				chunkUncomp.push(0);
				chunkStored.push(chunkBuf.sub(0, rawLen));
				chunksTotalBytes += rawLen;
			}
		}

		// Layout: [anchorCount, positionCount, anchorUncomp, anchorStoredLen, chunkCount,
		//          chunkTable (chunkCount * 12 bytes: offset, storedLen, uncompLen),
		//          anchorStoredBytes, chunk0Bytes, ...]
		var tableAt = 20,
			anchorAt = tableAt + chunkCount * 12,
			chunksAt = anchorAt + anchorStored.length,
			body = Bytes.alloc(chunksAt + chunksTotalBytes);
		body.setInt32(0, anchorCount);
		body.setInt32(4, positionCount);
		body.setInt32(8, anchorUncomp);
		body.setInt32(12, anchorStored.length);
		body.setInt32(16, chunkCount);
		body.blit(anchorAt, anchorStored, 0, anchorStored.length);
		var pos = chunksAt;
		for (chunk in 0...chunkCount) {
			var entryAt = tableAt + chunk * 12, data = chunkStored[chunk];
			body.setInt32(entryAt, pos);
			body.setInt32(entryAt + 4, data.length);
			body.setInt32(entryAt + 8, chunkUncomp[chunk]);
			body.blit(pos, data, 0, data.length);
			pos += data.length;
		}
		return {
			header: header,
			body: body,
			anchorCount: anchorCount,
			positionCount: positionCount
		};
	}

	/**
	 * A reader of `table`, what `toBytes` made of this table, for the process that wrote it: it has the ids of this process each index
	 * stands for, and of the table's bytes only the strings, which are the smaller part.
	 */
	public function resolved(table:Bytes):IrIdentityReader
		return IrIdentityReader.ofResolved(table, typeIndices.ids(typeEnds.length), symbolIndices.ids(symbols.length),
			anchorIndices.ids(anchors.length), positionIds());

	function positionIds():IntColumn {
		var ids = new IntColumn();
		ids.reserve(positions.length);
		for (index in 0...positions.length)
			ids.push(positions[index]);
		return ids;
	}

	/** Puts the length of each table in its section of `lengths`. */
	function measure(lengths:Array<Int>):Void {
		lengths[IrBodyCodec.STRING_ENDS] = strings.length;
		lengths[IrBodyCodec.STRING_BYTES] = stringSize;
		lengths[IrBodyCodec.TYPE_ENDS] = typeEnds.length;
		lengths[IrBodyCodec.TYPE_BYTES] = typeBytes.length;
		lengths[IrBodyCodec.SYMBOLS] = symbols.length;
		lengths[IrBodyCodec.ANCHORS] = anchors.length;
		lengths[IrBodyCodec.POSITION_TABLE] = positions.length * IrBodyCodec.POSITION_STRIDE;
	}

	/** Writes the tables into `bytes` from `base`, each at its section's offset (`measure`, `IrBodyCodec.place`). Ends the table. */
	function fill(bytes:Bytes, base:Int, offsets:Array<Int>):Void {
		// Write each name once, directly into its final section, with the cumulative byte offset alongside.
		var endAt = base + offsets[IrBodyCodec.STRING_ENDS], textAt = base + offsets[IrBodyCodec.STRING_BYTES], end = 0;
		for (text in strings) {
			Bytes.setString(bytes, textAt + end, text);
			end += text.byteLength();
			bytes.setInt32(endAt, end);
			endAt += 4;
		}
		typeEnds.writeTo(bytes, base + offsets[IrBodyCodec.TYPE_ENDS]);
		symbols.writeTo(bytes, base + offsets[IrBodyCodec.SYMBOLS]);
		anchors.writeTo(bytes, base + offsets[IrBodyCodec.ANCHORS]);
		writePositions(bytes, base + offsets[IrBodyCodec.POSITION_TABLE]);
		var types = typeBytes.toBytes();
		bytes.blit(base + offsets[IrBodyCodec.TYPE_BYTES], types, 0, types.length);
	}

	/** The index of `text` among the strings, with lambda ordinals left out in a fingerprint. */
	public function string(text:String):Int {
		if (text.isEmpty() && emptyStringIndex >= 0)
			return emptyStringIndex;
		var written = fingerprint ? IrTypeCodec.withoutOrdinals(text) : text;
		var before = strings.length, index = stringIndices.intern(written);
		if (index == before) {
			stringSize += written.byteLength();
		}
		if (text.isEmpty())
			emptyStringIndex = index;
		return index;
	}

	/** The index among the types of the type with id `id`. */
	public function type(id:Int):Int {
		var known = typeIndices.get(id);
		if (known >= 0)
			return known;
		var index = typeEnds.length;
		IrTypeCodec.writeType(typeBytes, IrTypeIds.type(id), 0, fingerprint);
		typeEnds.push(typeBytes.length);
		typeIndices.set(id, index);
		return index;
	}

	/** The index among the symbols of the symbol with id `id`. */
	public function symbol(id:Int):Int {
		var known = symbolIndices.get(id);
		if (known >= 0)
			return known;
		var index = symbols.length;
		symbols.push(string(IrSymbol.at(id).name));
		symbolIndices.set(id, index);
		return index;
	}

	/** The index among the anchors of anchor `id`, written by its file and name, which outlive this process's numbering. */
	public function anchor(id:Int):Int {
		var known = anchorIndices.get(id);
		if (known >= 0)
			return known;
		var entry = compiler.core.SourceAnchor.at(id),
			text = string(entry.path + "\n" + entry.key),
			index = anchors.length;
		anchors.push(text);
		anchorIndices.set(id, index);
		return index;
	}

	/** The index among the positions of `position`: its flags, reason, anchor, span and inline site (`IrBodyCodec.POSITION_STRIDE`). */
	public function position(position:IrPosition):Int {
		var posId = position.toInt();
		var known = positionIndices.get(posId);
		if (known >= 0)
			return known;
		// Intern in encounter order, exactly as for an immediately written position.
		var reason = position.generatedReasonSymbol();
		if (reason >= 0 && reasonStringIndices.get(reason) < 0)
			reasonStringIndices.set(reason, string(IrSymbol.at(reason).name));
		if (position.located())
			anchor(position.anchor());
		// The call first, so an entry only names entries before it. The name of the function shares the reasons' indices.
		if (position.isInlined()) {
			var from = position.inlinedFunction();
			if (reasonStringIndices.get(from) < 0)
				reasonStringIndices.set(from, string(IrSymbol.at(from).name));
			this.position(position.inlinedAt());
		}
		var index = positions.length;
		positions.push(posId);
		positionIndices.set(posId, index);
		return index;
	}

	/** Expand each id once into its final words. Only file-local indexes go on disk. */
	function writePositions(bytes:Bytes, at:Int):Void
		writePositionRange(bytes, at, 0, positions.length);

	function writePositionRange(bytes:Bytes, at:Int, startIdx:Int, count:Int):Void {
		for (index in startIdx...startIdx + count) {
			var position = IrPosition.ofInt(positions[index]),
				reason = position.generatedReasonSymbol(),
				located = position.located();
			var flags = (located ? IrBodyCodec.LOCATED : 0)
				| (located && position.generatedText() ? IrBodyCodec.GENERATED_TEXT : 0)
				| (reason >= 0 ? IrBodyCodec.GENERATED : 0)
				| (position.isInlined() ? IrBodyCodec.INLINED : 0);
			bytes.setInt32(at, flags);
			bytes.setInt32(at + 4, reason >= 0 ? reasonStringIndices.get(reason) : -1);
			bytes.setInt32(at + 8, located ? anchorIndices.get(position.anchor()) : -1);
			bytes.setInt32(at + 12, located ? position.start() : 0);
			bytes.setInt32(at + 16, located ? position.end() : 0);
			bytes.setInt32(at + 20, located ? position.line() : 0);
			bytes.setInt32(at + 24, located ? position.column() : 0);
			bytes.setInt32(at + 28, located ? position.endLine() : 0);
			bytes.setInt32(at + 32, located ? position.endColumn() : 0);
			var inlined = position.isInlined();
			bytes.setInt32(at + 36, inlined ? reasonStringIndices.get(position.inlinedFunction()) : -1);
			bytes.setInt32(at + 40, inlined ? positionIndices.get(position.inlinedAt().toInt()) : -1);
			at += IrBodyCodec.POSITION_STRIDE * 4;
		}
	}

	/** Interns `posId` if not yet present, avoiding `IrPosition` work on cache hits. */
	inline function internPositionId(posId:Int):Void {
		if (positionIndices.get(posId) < 0)
			position(IrPosition.ofInt(posId));
	}

	/** Read-only lookup of a string already interned by `string`; safe from parallel workers once Phase 1 completes. */
	inline function knownString(text:String):Int {
		if (text.isEmpty())
			return emptyStringIndex;
		return stringIndices.find(text);
	}

	/** Read-only lookup of a type id already interned by `type`. */
	inline function knownType(id:Int):Int
		return typeIndices.get(id);

	/** Read-only lookup of a symbol id already interned by `symbol`. */
	inline function knownSymbol(id:Int):Int
		return symbolIndices.get(id);

	/** Read-only lookup of an anchor id already interned by `anchor`. */
	inline function knownAnchor(id:Int):Int
		return anchorIndices.get(id);

	/** Read-only lookup of a position int id already interned by `position`. */
	inline function knownPosition(posId:Int):Int
		return positionIndices.get(posId);
}

/**
 * Table indices by this process's ids. Dense for a file's table, which meets many ids; a map for one body's, where pages of an
 * array would cost more than the body. The dense form is in pages made as ids are met: a small file's table, as a compilation
 * unit's, pays for the ids it names, not for every id the process has given.
 */
private class IdIndices {
	static inline final PAGE_BITS = 8;
	static inline final PAGE_SIZE = 1 << PAGE_BITS;
	static inline final PAGE_MASK = PAGE_SIZE - 1;

	final dense:Bool;

	/** One more than the index of each id of a page, by id; 0 for none. */
	final pages:Array<Null<Array<Int>>> = [];

	final byKey:Map<Int, Int> = [];

	public function new(dense:Bool)
		this.dense = dense;

	/** The index of `id`, or -1 when it has none yet. */
	public inline function get(id:Int):Int {
		if (dense) {
			var at = id >>> PAGE_BITS, page = at < pages.length ? pages[at] : null;
			return page == null ? -1 : page[id & PAGE_MASK] - 1;
		}
		var known = byKey.get(id);
		return known == null ? -1 : known;
	}

	/** The ids by index, of the `count` given one: what `get` inverts, of a dense table. */
	public function ids(count:Int):Array<Int> {
		var result = [for (_ in 0...count) -1];
		for (at in 0...pages.length) {
			var page = pages[at];
			if (page != null)
				for (offset in 0...PAGE_SIZE)
					if (page[offset] != 0)
						result[page[offset] - 1] = (at << PAGE_BITS) + offset;
		}
		return result;
	}

	public function set(id:Int, index:Int):Void {
		if (!dense) {
			byKey.set(id, index);
			return;
		}
		var at = id >>> PAGE_BITS;
		if (at >= pages.length)
			pages.resize(at + 1);
		var page = pages[at];
		if (page == null)
			pages[at] = page = [for (_ in 0...PAGE_SIZE) 0];
		page[id & PAGE_MASK] = index + 1;
	}
}

/**
 * Reads the tables `IrIdentityWriter` wrote, giving each index this process's id. An entry is read and checked when first
 * asked for, and once: a file read in part resolves only what its bodies name.
 */
class IrIdentityReader {
	final bytes:Bytes;
	final offsets:Array<Int>;
	final lengths:Array<Int>;
	final stringCount:Int;
	final typeCount:Int;
	final symbolCount:Int;
	var anchorCount:Int;
	var positionCount:Int;

	// Deferred chunked body-only sections (`ANCHORS` + per-chunk `POSITION_TABLE`) kept compressed in the mapped store.
	var splitBody:Null<Bytes> = null;
	var splitAnchorAt:Int = 0;
	var splitAnchorLen:Int = 0;
	var splitAnchorUncomp:Int = 0;
	var splitAnchorsBytes:Null<Bytes> = null;
	var splitChunkCount:Int = 0;
	var splitPosChunks:Null<Array<Null<Bytes>>> = null;
	var splitPosCaches:Null<Array<Null<IntColumn>>> = null;
	#if hl
	var bodyLock:Null<std.thread.Mutex> = null;
	#end

	// Lazily allocated on first access per table so a restarted build that decodes 0 bodies allocates nothing for unused tables.
	var strings:Null<Array<Null<String>>> = null;
	var types:Null<Array<Int>> = null;
	var symbols:Null<Array<Int>> = null;
	var anchors:Null<Array<Int>> = null;
	var positions:Null<IntColumn> = null;

	/** The table `IrIdentityWriter.toBytes` wrote. */
	public static function of(bytes:Bytes):IrIdentityReader {
		var offsets:Array<Int> = [], lengths:Array<Int> = [];
		if (IrBodyCodec.readSections(bytes, offsets, lengths) != IrBodyCodec.IDENTITIES)
			throw new InternalError("Not an IR identity table");
		for (section in 0...IrBodyCodec.SECTIONS)
			if (lengths[section] != 0 && !IrBodyCodec.isIdentity(section))
				throw new InternalError('An IR identity table has section $section');
		return new IrIdentityReader(bytes, offsets, lengths);
	}

	/** A split identity table (`IrIdentityWriter.toSplitBytes`): header sections ready now, anchors & position chunks decompressed on demand. */
	public static function ofSplit(headerBytes:Bytes, bodyRaw:Bytes, anchorCount:Int,
			positionCount:Int):IrIdentityReader {
		if (bodyRaw.length < 20)
			throw new InternalError("Truncated IR body identity table");
		var aCount = bodyRaw.getInt32(0),
			pCount = bodyRaw.getInt32(4),
			aUncomp = bodyRaw.getInt32(8),
			aLen = bodyRaw.getInt32(12),
			chunkCount = bodyRaw.getInt32(16);
		var expectedChunks = pCount == 0 ? 0 : ((pCount - 1) >> IrIdentityWriter.POSITION_CHUNK_SHIFT) + 1;
		var anchorAt = 20 + chunkCount * 12;
		if (aCount != anchorCount || pCount != positionCount || chunkCount != expectedChunks || aUncomp < 0 || aLen < 0
			|| anchorAt + aLen > bodyRaw.length)
			throw new InternalError("Invalid IR body identity table");
		var reader = of(headerBytes);
		reader.anchorCount = anchorCount;
		reader.positionCount = positionCount;
		reader.splitBody = bodyRaw;
		reader.splitAnchorAt = anchorAt;
		reader.splitAnchorLen = aLen;
		reader.splitAnchorUncomp = aUncomp;
		reader.splitChunkCount = chunkCount;
		if (chunkCount > 0) {
			reader.splitPosChunks = [for (_ in 0...chunkCount) null];
			reader.splitPosCaches = [for (_ in 0...chunkCount) null];
		}
		#if hl
		reader.bodyLock = new std.thread.Mutex();
		#end
		return reader;
	}

	function ensureSplitAnchors():Bytes {
		var known = splitAnchorsBytes;
		if (known != null)
			return known;
		#if hl
		var lock = bodyLock;
		if (lock != null)
			lock.acquire();
		try {
		#end
		var existing = splitAnchorsBytes;
		if (existing != null) {
			#if hl
			if (lock != null)
				lock.release();
			#end
			return existing;
		}
		var body = splitBody;
		if (body == null)
			throw new InternalError("Missing IR body identity table");
		var raw = splitAnchorUncomp > 0
			? compiler.core.HostCompression.decompress(body, splitAnchorAt, splitAnchorLen, splitAnchorUncomp)
			: Bytes.view(body, splitAnchorAt, splitAnchorLen);
		if (raw.length != anchorCount * 4)
			throw new InternalError("Invalid IR anchor identity table");
		publish();
		splitAnchorsBytes = raw;
		#if hl
		if (lock != null)
			lock.release();
		#end
		return raw;
		#if hl
	} catch (error:Exception) {
		if (lock != null)
			lock.release();
		throw error;
	}
		#end
	}

	function ensurePositionChunk(chunk:Int):Bytes {
		var chunks = splitPosChunks;
		if (chunks == null || chunk < 0 || chunk >= splitChunkCount)
			throw new InternalError('IR body names position chunk $chunk, which it does not have');
		var known = chunks[chunk];
		if (known != null)
			return known;
		#if hl
		var lock = bodyLock;
		if (lock != null)
			lock.acquire();
		try {
		#end
		var existing = chunks[chunk];
		if (existing != null) {
			#if hl
			if (lock != null)
				lock.release();
			#end
			return existing;
		}
		var body = splitBody;
		if (body == null)
			throw new InternalError("Missing IR body identity table");
		var entryAt = 20 + chunk * 12,
			offset = body.getInt32(entryAt),
			storedLen = body.getInt32(entryAt + 4),
			uncompLen = body.getInt32(entryAt + 8);
		if (offset < 0 || storedLen < 0 || offset + storedLen > body.length || uncompLen < 0)
			throw new InternalError("Invalid IR position chunk in query store");
		var raw = uncompLen > 0
			? compiler.core.HostCompression.decompress(body, offset, storedLen, uncompLen)
			: Bytes.view(body, offset, storedLen);
		publish();
		chunks[chunk] = raw;
		#if hl
		if (lock != null)
			lock.release();
		#end
		return raw;
		#if hl
	} catch (error:Exception) {
		if (lock != null)
			lock.release();
		throw error;
	}
		#end
	}

	function ensurePositionChunkCache(chunk:Int):IntColumn {
		var caches = splitPosCaches;
		if (caches == null)
			throw new InternalError("Missing IR position cache");
		var known = caches[chunk];
		if (known != null)
			return known;
		var startIdx = chunk << IrIdentityWriter.POSITION_CHUNK_SHIFT,
			count = positionCount - startIdx;
		if (count > IrIdentityWriter.POSITION_CHUNK_SIZE)
			count = IrIdentityWriter.POSITION_CHUNK_SIZE;
		var cache = new IntColumn();
		cache.resize(count);
		for (i in 0...count)
			cache[i] = -1;
		publish();
		caches[chunk] = cache;
		return cache;
	}

	/** A reader of `table` with every index but the strings' resolved (`IrIdentityWriter.resolved`), holding a copy of the strings alone. */
	@:allow(compiler.ir.codec)
	static function ofResolved(table:Bytes, types:Array<Int>, symbols:Array<Int>, anchors:Array<Int>,
			positions:IntColumn):IrIdentityReader {
		var offsets:Array<Int> = [], lengths:Array<Int> = [];
		IrBodyCodec.readSections(table, offsets, lengths);
		var ends = lengths[IrBodyCodec.STRING_ENDS] * 4, size = lengths[IrBodyCodec.STRING_BYTES];
		var strings = Bytes.alloc(ends + size);
		strings.blit(0, table, offsets[IrBodyCodec.STRING_ENDS], ends);
		strings.blit(ends, table, offsets[IrBodyCodec.STRING_BYTES], size);
		offsets[IrBodyCodec.STRING_ENDS] = 0;
		offsets[IrBodyCodec.STRING_BYTES] = ends;
		var reader = new IrIdentityReader(strings, offsets, lengths);
		reader.types = types;
		reader.symbols = symbols;
		reader.anchors = anchors;
		reader.positions = positions;
		reader.anchorCount = anchors.length;
		reader.positionCount = positions.length;
		return reader;
	}

	@:allow(compiler.ir.codec)
	function new(bytes:Bytes, offsets:Array<Int>, lengths:Array<Int>) {
		this.bytes = bytes;
		this.offsets = offsets;
		this.lengths = lengths;
		if (lengths[IrBodyCodec.POSITION_TABLE] % IrBodyCodec.POSITION_STRIDE != 0)
			throw new InternalError("Invalid IR position table");
		stringCount = lengths[IrBodyCodec.STRING_ENDS];
		typeCount = lengths[IrBodyCodec.TYPE_ENDS];
		symbolCount = lengths[IrBodyCodec.SYMBOLS];
		anchorCount = lengths[IrBodyCodec.ANCHORS];
		positionCount = Math.trunc(lengths[IrBodyCodec.POSITION_TABLE] / IrBodyCodec.POSITION_STRIDE);
	}

	/**
	 * Orders what was written before a cache, or a text, is stored where other threads read it without a lock: bodies of one table
	 * are decoded on several threads at once (`IrFunctionTable.evict`). Two that miss the same entry each store the same.
	 */
	static inline function publish():Void {
		runtime.memory.MemoryFence.full();
	}

	/** Moves the texts and the positions out of the heap (`ColdArena`), for a table a waiting server keeps to read bodies by. */
	public function keepCold():Void {
		compiler.core.ColdArena.keep(bytes);
		var anc = splitAnchorsBytes;
		if (anc != null && splitAnchorUncomp > 0)
			compiler.core.ColdArena.keep(anc);
		var chunks = splitPosChunks;
		if (chunks != null)
			for (chunk in chunks)
				if (chunk != null)
					compiler.core.ColdArena.keep(chunk);
		var caches = splitPosCaches;
		if (caches != null)
			for (cache in caches)
				if (cache != null)
					cache.keepCold();
		var positions = this.positions;
		if (positions != null)
			positions.keepCold();
	}

	public function text(index:Int):String {
		if (index < 0 || index >= stringCount)
			throw new InternalError('IR body names string $index, which it does not have');
		var cache = strings;
		if (cache == null) {
			cache = [for (_ in 0...stringCount) null];
			publish();
			strings = cache;
		}
		var known = cache[index];
		if (known != null)
			return known;
		var start = index == 0 ? 0 : int(IrBodyCodec.STRING_ENDS, index - 1), end = int(IrBodyCodec.STRING_ENDS, index);
		if (start < 0 || end < start || end > lengths[IrBodyCodec.STRING_BYTES])
			throw new InternalError("Invalid IR body string table");
		var text = bytes.getString(offsets[IrBodyCodec.STRING_BYTES] + start, end - start);
		publish();
		cache[index] = text;
		return text;
	}

	public function type(index:Int):Int {
		if (index < 0 || index >= typeCount)
			throw new InternalError('IR body names type $index, which it does not have');
		var cache = types;
		if (cache == null) {
			cache = [for (_ in 0...typeCount) -1];
			publish();
			types = cache;
		}
		var known = cache[index];
		if (known >= 0)
			return known;
		var start = index == 0 ? 0 : int(IrBodyCodec.TYPE_ENDS, index - 1), end = int(IrBodyCodec.TYPE_ENDS, index);
		if (start < 0 || end < start || end > lengths[IrBodyCodec.TYPE_BYTES])
			throw new InternalError("Invalid IR body type table");
		var input = new BytesReader(Bytes.view(bytes, offsets[IrBodyCodec.TYPE_BYTES] + start, end - start));
		var type = try IrTypeCodec.readType(input, end - start,
			0) catch (_:EndOfBytes) throw new InternalError("Truncated IR body type");
		if (input.position != end - start)
			throw new InternalError("Trailing IR body type data");
		var id = IrTypeIds.id(type);
		cache[index] = id;
		return id;
	}

	public function symbol(index:Int):Int {
		if (index < 0 || index >= symbolCount)
			throw new InternalError('IR body names symbol $index, which it does not have');
		var cache = symbols;
		if (cache == null) {
			cache = [for (_ in 0...symbolCount) -1];
			publish();
			symbols = cache;
		}
		var known = cache[index];
		if (known >= 0)
			return known;
		var id = IrSymbol.of(text(int(IrBodyCodec.SYMBOLS, index))).id;
		cache[index] = id;
		return id;
	}

	public function anchor(index:Int):Int {
		if (index < 0 || index >= anchorCount)
			throw new InternalError('IR body names anchor $index, which it does not have');
		var cache = anchors;
		if (cache == null) {
			cache = [for (_ in 0...anchorCount) -1];
			publish();
			anchors = cache;
		}
		var known = cache[index];
		if (known >= 0)
			return known;
		var textIndex = splitBody != null ? ensureSplitAnchors().getInt32(index * 4) : int(IrBodyCodec.ANCHORS, index);
		var parts = text(textIndex).splitOnce("\n");
		if (parts == null || parts.before.isEmpty())
			throw new InternalError("Invalid IR source anchor");
		var id = compiler.core.SourceAnchor.of(parts.before, parts.after).id;
		cache[index] = id;
		return id;
	}

	/** Decodes entry `index` of a `POSITION_TABLE` at byte offset `tableOffset` in `source`, resolving anchors and reasons in `identities`. */
	@:allow(compiler.ir.codec)
	static function decodePosition(source:Bytes, tableOffset:Int, index:Int, identities:IrIdentityReader):IrPosition {
		var base = tableOffset + index * IrBodyCodec.POSITION_STRIDE * 4;
		var flags = source.getInt32(base);
		if (flags < 0 || flags > 15)
			throw new InternalError("Invalid IR position flags");
		var reason = flags & IrBodyCodec.GENERATED != 0 ? identities.text(source.getInt32(base + 4)) : null;
		var position = flags & IrBodyCodec.LOCATED == 0 ? IrPosition.make(false, 0, 0, 0, 0, 0, 0, 0, false,
			reason) : IrPosition.make(true, identities.anchor(source.getInt32(base + 8)), source.getInt32(base + 12),
			source.getInt32(base + 16), source.getInt32(base + 20), source.getInt32(base + 24),
			source.getInt32(base + 28), source.getInt32(base + 32), flags & IrBodyCodec.GENERATED_TEXT != 0, reason);
		if (flags & IrBodyCodec.INLINED == 0)
			return position;
		var call = source.getInt32(base + 40);
		if (call < 0 || call >= index)
			throw new InternalError("Invalid IR inline site");
		return position.inlinedFrom(IrSymbol.of(identities.text(source.getInt32(base + 36))).id,
			identities.position(call));
	}

	public function position(index:Int):IrPosition {
		if (index < 0 || index >= positionCount)
			throw new InternalError('IR body names position $index, which it does not have');
		if (splitBody != null) {
			var chunk = index >> IrIdentityWriter.POSITION_CHUNK_SHIFT,
				local = index & IrIdentityWriter.POSITION_CHUNK_MASK,
				chunkCache = ensurePositionChunkCache(chunk),
				known = chunkCache[local];
			if (known >= 0)
				return IrPosition.ofInt(known);
			var raw = ensurePositionChunk(chunk),
				pos = decodePositionAt(raw, local * IrBodyCodec.POSITION_STRIDE * 4, index, this);
			chunkCache[local] = pos.toInt();
			return pos;
		}
		var cache = positions;
		if (cache == null) {
			cache = new IntColumn();
			cache.resize(positionCount);
			for (entry in 0...positionCount)
				cache[entry] = -1;
			publish();
			positions = cache;
		}
		var known = cache[index];
		if (known >= 0)
			return IrPosition.ofInt(known);
		var pos = decodePositionAt(bytes, offsets[IrBodyCodec.POSITION_TABLE] + index * IrBodyCodec.POSITION_STRIDE * 4,
			index, this);
		cache[index] = pos.toInt();
		return pos;
	}

	static function decodePositionAt(source:Bytes, base:Int, index:Int, identities:IrIdentityReader):IrPosition {
		var flags = source.getInt32(base);
		if (flags < 0 || flags > 15)
			throw new InternalError("Invalid IR position flags");
		var reason = flags & IrBodyCodec.GENERATED != 0 ? identities.text(source.getInt32(base + 4)) : null;
		var position = flags & IrBodyCodec.LOCATED == 0 ? IrPosition.make(false, 0, 0, 0, 0, 0, 0, 0, false,
			reason) : IrPosition.make(true, identities.anchor(source.getInt32(base + 8)), source.getInt32(base + 12),
			source.getInt32(base + 16), source.getInt32(base + 20), source.getInt32(base + 24),
			source.getInt32(base + 28), source.getInt32(base + 32), flags & IrBodyCodec.GENERATED_TEXT != 0, reason);
		if (flags & IrBodyCodec.INLINED == 0)
			return position;
		var call = source.getInt32(base + 40);
		if (call < 0 || call >= index)
			throw new InternalError("Invalid IR inline site");
		return position.inlinedFrom(IrSymbol.of(identities.text(source.getInt32(base + 36))).id,
			identities.position(call));
	}

	inline function int(section:Int, index:Int):Int
		return bytes.getInt32(offsets[section] + index * 4);
}
