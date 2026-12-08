package compiler.query;

import compiler.core.InternalError;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryKind.QueryRead;
import haxe.io.Bytes;

/**
 * A key as a store holds it: a name that denotes the same key in every process (ADR 0025 decision 3). Only a kind's
 * `QueryKeyIdentity` makes one, so a process-local id cannot be written where a key goes.
 */
abstract StableKey(String) {
	inline function new(name:String)
		this = name;

	public inline function toString():String
		return this;

	@:allow(compiler.query)
	static inline function of(name:String):StableKey
		return new StableKey(name);
}

/**
 * How a kind's keys, dense ids of one process, are named in a store and found again in another: `nameOf` gives a key's name,
 * `keyOf` the key a name denotes in this process (giving it an id when it has none), or -1 when the name denotes nothing any
 * more, whose memos are then dropped.
 */
class QueryKeyIdentity {
	final nameOf:Int->String;
	final keyOf:String->Int;

	public function new(@:escaping nameOf:Int->String, @:escaping keyOf:String->Int) {
		this.nameOf = nameOf;
		this.keyOf = keyOf;
	}

	public inline function stable(key:Int):StableKey
		return StableKey.of(nameOf(key));

	public inline function key(stable:StableKey):Int
		return keyOf(stable.toString());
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

/**
 * Writes a store: Ints, floats, names and keys into one buffer, every name and key once into the file's name table. The file
 * is the magic, the version, the checksum of what follows it (`SegmentChecksum`), the header's Ints, the name table, then what
 * the kinds wrote, each kind in a section of its own.
 */
class QueryStoreWriter {
	public static inline final MAGIC = 0x53514851; // "QHQS", little-endian
	public static inline final VERSION = 4;

	var body:Bytes = Bytes.alloc(1 << 16);
	var length = 0;
	final nameIds:Map<String, Int> = [];
	final names:Array<String> = [];

	@:allow(compiler.query)
	function new() {}

	public inline function int(value:Int):Void {
		ensure(4);
		body.setInt32(length, value);
		length += 4;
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
		ensure(count * 4);
		for (index in from...from + count) {
			body.setInt32(length, values[index]);
			length += 4;
		}
	}

	public inline function float(value:Float):Void {
		ensure(8);
		body.setDouble(length, value);
		length += 8;
	}

	/** Text a kind writes, such as a string in a value: an index into the name table. */
	public inline function text(value:String):Void
		int(nameId(value));

	public inline function key(value:StableKey):Void
		int(nameId(value.toString()));

	/** Bytes a kind or table writes as they are, such as an encoding of its own: their length, then them, padded to four. */
	public function bytes(value:Bytes):Void {
		var padded = (value.length + 3) & ~3;
		int(value.length);
		ensure(padded);
		body.blit(length, value, 0, value.length);
		body.fill(length + value.length, padded - value.length, 0);
		length += padded;
	}

	/**
	 * Starts a section whose length is written before it once it ends (`endSection`); returns where it starts. A reader can step over
	 * a section without reading it (`QueryStoreReader.skipSection`).
	 */
	public function beginSection():Int {
		int(0);
		return length;
	}

	public function endSection(start:Int):Void
		body.setInt32(start - 4, length - start);

	@:allow(compiler.query)
	function finish(header:Array<Int>):Bytes {
		var table = new haxe.io.BytesOutput();
		table.bigEndian = false;
		table.writeInt32(MAGIC);
		table.writeInt32(VERSION);
		table.writeInt32(0);
		table.writeInt32(0);
		table.writeInt32(header.length);
		for (value in header)
			table.writeInt32(value);
		table.writeInt32(names.length);
		for (name in names) {
			var bytes = Bytes.ofString(name);
			table.writeInt32(bytes.length);
			table.write(bytes);
		}
		table.writeInt32(length);
		table.writeFullBytes(body, 0, length);
		var segment = table.getBytes(), sum = SegmentChecksum.of(segment, SegmentChecksum.START);
		segment.setInt32(8, sum.first);
		segment.setInt32(12, sum.second);
		return segment;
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

	inline function ensure(extra:Int):Void
		if (length + extra > body.length) {
			var size = body.length * 2;
			while (size < length + extra)
				size *= 2;
			var grown = Bytes.alloc(size);
			grown.blit(0, body, 0, length);
			body = grown;
		}
}

/** Reads what `QueryStoreWriter` wrote; positions are in the body. */
class QueryStoreReader {
	final source:Bytes;
	final names:Array<String>;
	final start:Int;
	final end:Int;

	/** The header's Ints. */
	public final header:Array<Int>;

	var position:Int;

	function new(bytes:Bytes, names:Array<String>, header:Array<Int>, start:Int, end:Int) {
		this.source = bytes;
		this.names = names;
		this.header = header;
		this.start = start;
		this.end = end;
		position = start;
	}

	/**
	 * A reader of `bytes`, or null when they are not a store of this version: a store another build wrote is not read. Throws
	 * `StoreUnreadable` when they are one damaged or cut short.
	 */
	@:allow(compiler.query)
	static function open(bytes:Bytes):Null<QueryStoreReader> {
		if (bytes.length < 8 || bytes.getInt32(0) != QueryStoreWriter.MAGIC
			|| bytes.getInt32(4) != QueryStoreWriter.VERSION)
			return null;
		if (bytes.length < SegmentChecksum.START)
			throw new StoreUnreadable("a query store segment is cut short");
		var sum = SegmentChecksum.of(bytes, SegmentChecksum.START);
		if (bytes.getInt32(8) != sum.first || bytes.getInt32(12) != sum.second)
			throw new StoreUnreadable("a query store segment does not match its checksum");
		var at = SegmentChecksum.START;
		function next():Int {
			if (at + 4 > bytes.length)
				throw new StoreUnreadable("a query store segment is cut short");
			var value = bytes.getInt32(at);
			at += 4;
			return value;
		}
		var header = [for (_ in 0...next()) next()];
		var count = next(), names = [];
		for (_ in 0...count) {
			var size = next();
			if (size < 0 || at + size > bytes.length)
				throw new StoreUnreadable("a query store segment is cut short");
			names.push(bytes.getString(at, size));
			at += size;
		}
		var size = next();
		if (size < 0 || at + size != bytes.length)
			throw new StoreUnreadable("a query store segment is cut short");
		return new QueryStoreReader(bytes, names, header, at, at + size);
	}

	public inline function int():Int {
		if (position + 4 > end)
			throw new InternalError("truncated query store");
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
		var value = source.getDouble(position);
		position += 8;
		return value;
	}

	public inline function text():String
		return names[nameIndex()];

	public inline function key():StableKey
		return StableKey.of(names[nameIndex()]);

	/** Bytes written by `QueryStoreWriter.bytes`, copied out of the store. */
	public function bytes():Bytes {
		var size = int();
		if (size < 0 || position + size > end)
			throw new InternalError("truncated query store");
		var value = source.sub(position, size);
		position += (size + 3) & ~3;
		return value;
	}

	inline function nameIndex():Int {
		var index = int();
		if (index < 0 || index >= names.length)
			throw new InternalError("invalid name in query store");
		return index;
	}

	/** Steps over a section (`QueryStoreWriter.beginSection`), and returns where it starts. */
	public function skipSection():Int {
		var length = int(), start = tell();
		if (length < 0)
			throw new compiler.core.InternalError("invalid section in query store");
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

	@:allow(compiler.query.QueryDatabase)
	function new(bySaved:Array<Null<QueryKindBase>>)
		this.bySaved = bySaved;

	/** The read `saved` as this process records it, or -1 when what it read is not in this process: its reader is dropped. */
	public function read(saved:Int):Int {
		var index = QueryRead.kind(saved);
		var kind = index < bySaved.length ? bySaved[index] : null;
		if (kind == null)
			return -1;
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

	public function new(identity:String, segments:Array<Bytes>, shifted = false) {
		this.identity = identity;
		this.segments = segments;
		this.shifted = shifted;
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
}

/**
 * A store on disk that cannot be read: a segment damaged or cut short (its checksum says so), or one whose files went away under
 * the reader. A build then discards the store and builds without it (`compiler.tools.CompilerSession`).
 */
class StoreUnreadable extends haxe.Exception {}

/**
 * The checksum a segment holds of its bytes after it (`QueryStoreWriter.finish`): eight lanes of 32-bit multiply-rotate rounds
 * over little-endian words, folded into two Ints. It finds a damaged or truncated segment, not a change made on purpose. Under
 * HashLink the runtime computes it (`native/runtime/store.c`, which this mirrors).
 */
class SegmentChecksum {
	/** Where the checksummed bytes start: after the magic, the version and the checksum. */
	public static inline final START = 16;

	static inline final P1 = 0x9E3779B1;
	static inline final P2 = 0x85EBCA77;
	static inline final P3 = 0xC2B2AE3D;

	public static function of(bytes:Bytes, from:Int):{first:Int, second:Int} {
		#if hl
		var output = Bytes.alloc(8);
		native(bytes.getData(), from, bytes.length - from, output.getData());
		return {first: output.getInt32(0), second: output.getInt32(4)};
		#else
		var length = bytes.length - from, lanes = [for (lane in 0...8)(lane + 1) * P1], index = 0;
		while (index + 32 <= length) {
			for (lane in 0...8)
				lanes[lane] = round(lanes[lane], bytes.getInt32(from + index + lane * 4));
			index += 32;
		}
		var lane = 0;
		while (index + 4 <= length) {
			lanes[lane] = round(lanes[lane], bytes.getInt32(from + index));
			index += 4;
			lane++;
		}
		if (index < length) {
			var word = 0, shift = 0;
			while (index < length) {
				word |= bytes.get(from + index) << shift;
				index++;
				shift += 8;
			}
			lanes[lane] = round(lanes[lane], word);
		}
		return {first: fold(lanes, 0, length), second: fold(lanes, 4, length)};
		#end
	}

	#if hl
	@:hlNative("haxeon_runtime", "__store_checksum")
	static function native(input:hl.Bytes, offset:Int, length:Int, output:hl.Bytes):Void {}
	#else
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
