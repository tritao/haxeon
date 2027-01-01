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

	/** Expand each id once into its final nine words. Only file-local indexes go on disk. */
	function writePositions(bytes:Bytes, at:Int):Void {
		for (index in 0...positions.length) {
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
	final anchorCount:Int;
	final positionCount:Int;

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
		var input = new BytesReader(bytes.sub(offsets[IrBodyCodec.TYPE_BYTES] + start, end - start));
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
		var parts = text(int(IrBodyCodec.ANCHORS, index)).splitOnce("\n");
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
		var pos = decodePosition(bytes, offsets[IrBodyCodec.POSITION_TABLE], index, this);
		cache[index] = pos.toInt();
		return pos;
	}

	inline function int(section:Int, index:Int):Int
		return bytes.getInt32(offsets[section] + index * 4);
}
