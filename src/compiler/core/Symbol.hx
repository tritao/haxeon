package compiler.core;

import compiler.core.ByteText;
import sys.thread.Mutex;

/**
 * Process-wide interned identifier handle, represented as an unboxed dense `Int`.
 *
 * `NONE` (`0`) is pre-interned to `""`. Every non-empty string receives a unique positive id on first
 * `SymbolTable.intern(name)` call, so identifier equality is a single integer comparison (`==` / `eq`)
 * and keyed lookups can use integer maps (`SymbolMap<V>`) instead of hashing and comparing `String`s.
 *
 * Ids are assigned in the order strings are first seen in the process, so they may index tables or
 * compare for equality, but must never decide the output order of anything a build emits (iterate in
 * program order or sort by `name()`).
 */
enum abstract SymbolId(Int) {
	/** Sentinel symbol pre-interned to `""`. */
	var NONE = 0;

	inline function new(id:Int)
		this = id;

	/** True when this is `SymbolId.NONE` (`0`, representing `""`). */
	public inline function isNone():Bool
		return this == 0;

	/** Underlying dense integer id (`0` for `NONE`). */
	public inline function toInt():Int
		return this;

	/** Reconstructs a `SymbolId` from its raw dense integer id. */
	public static inline function fromInt(id:Int):SymbolId
		return new SymbolId(id);

	/** Value equality on the underlying integer id. */
	public inline function eq(other:SymbolId):Bool
		return this == other.toInt();

	@:op(A == B)
	static inline function equals(a:SymbolId, b:SymbolId):Bool
		return a.toInt() == b.toInt();

	@:op(A != B)
	static inline function notEquals(a:SymbolId, b:SymbolId):Bool
		return a.toInt() != b.toInt();

	/** Returns the interned `String` for this symbol (lock-free fast path via `SymbolTable.nameOf`). */
	public inline function name():String
		return SymbolTable.nameOf(abstract);

	/** String representation (the interned name). */
	public inline function toString():String
		return SymbolTable.nameOf(abstract);
}

/**
 * Process-wide thread-safe string interner backing `SymbolId`.
 *
 * `SymbolId.NONE` (`0`) is pre-interned to `""`.
 * The first `FAST_SIZE` (4096) symbols live in a fixed flat array for single-load lock-free `nameOf`
 * lookups; symbols beyond `FAST_SIZE` live in fixed-size chunks that never move once allocated, so
 * `nameOf` never needs a lock once an id has been returned by `intern`.
 */
@:threadSafe
class SymbolTable {
	static inline final FAST_SIZE = 4096;
	static inline final CHUNK_BITS = 12;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;
	static inline final CHUNK_MASK = CHUNK_SIZE - 1;
	static inline final SHARD_BITS = 4;
	static inline final SHARD_COUNT = 1 << SHARD_BITS;

	/** What stands between the two names `internPair` joins; no name has it. */
	public static inline final PAIR_SEPARATOR = "\u0001";

	@:processWide("the joined name of each pair of symbols met, sharded as `shards` is")
	static final pairShards:Array<SymbolPairShard> = [for (_ in 0...SHARD_COUNT) new SymbolPairShard()];

	@:processWide("guards assigning new dense symbol ids and growing chunks across shards")
	static final allocLock = new Mutex();

	@:processWide("sharded interning maps so parallel workers do not contend on one global map/lock")
	static final shards:Array<SymbolShard> = [for (_ in 0...SHARD_COUNT) new SymbolShard()];

	@:processWide("first 4096 interned symbol names for single-load lock-free lookup; slot 0 is NONE (empty string)")
	static final fastNames:Array<Null<String>> = [for (i in 0...FAST_SIZE) i == 0 ? "" : null];

	@:processWide("interned symbol names beyond FAST_SIZE by id: chunks never move once allocated")
	static final chunks:Array<Null<Array<Null<String>>>> = [for (_ in 0...1 << 11) null];

	@:processWide("number of interned symbols including NONE (0), written under allocLock")
	static var symbolCount = 1;

	static inline function shardOf(name:String):SymbolShard {
		var len = name.byteLength();
		var h = len;
		if (len > 0) {
			h = h * 31 + ByteText.at(name, 0);
			h = h * 31 + ByteText.at(name, len - 1);
			h = h * 31 + ByteText.at(name, len >>> 1);
		}
		h ^= h >>> 8;
		return shards[h & (SHARD_COUNT - 1)];
	}

	/** Interns `name` and returns its process-wide `SymbolId`. Returns `SymbolId.NONE` for `""`. */
	public static function intern(name:String):SymbolId {
		if (name.isEmpty())
			return SymbolId.NONE;
		var shard = shardOf(name);
		shard.hold();
		var existing = shard.byName.find(name);
		if (existing >= 0) {
			shard.lock.release();
			return SymbolId.fromInt(existing);
		}
		allocLock.acquire();
		var id = symbolCount;
		if (id < FAST_SIZE) {
			fastNames[id] = name;
		} else {
			var overflowId = id - FAST_SIZE, ci = overflowId >> CHUNK_BITS;
			var chunk = chunks[ci];
			if (chunk == null) {
				if (ci >= chunks.length) {
					allocLock.release();
					shard.lock.release();
					throw new InternalError('More than ${FAST_SIZE + chunks.length * CHUNK_SIZE} interned symbols');
				}
				chunk = [];
				chunk.resize(CHUNK_SIZE);
				chunks[ci] = chunk;
			}
			chunk[overflowId & CHUNK_MASK] = name;
		}
		symbolCount = id + 1;
		allocLock.release();
		shard.byName.add(name, id);
		shard.lock.release();
		return SymbolId.fromInt(id);
	}

	/**
	 * Interns the names of `left` and `right` joined by `PAIR_SEPARATOR`: a pair met again is found by the two ids, without making
	 * the joined name.
	 */
	public static function internPair(left:SymbolId, right:SymbolId):SymbolId {
		var key = new SymbolPair(left.toInt(), right.toInt()),
			shard = pairShards[(left.toInt() ^ right.toInt()) & (SHARD_COUNT - 1)];
		shard.lock.acquire();
		var known = shard.byPair.get(key);
		shard.lock.release();
		if (known != null)
			return SymbolId.fromInt(known);
		var joined = intern(left.name() + PAIR_SEPARATOR + right.name());
		shard.lock.acquire();
		shard.byPair.set(key, joined.toInt());
		shard.lock.release();
		return joined;
	}

	/**
	 * Looks up `name` without interning it.
	 * Returns `SymbolId.NONE` if `name` is `""` or has not been interned yet.
	 */
	public static function known(name:String):SymbolId {
		if (name.isEmpty())
			return SymbolId.NONE;
		var shard = shardOf(name);
		shard.hold();
		var existing = shard.byName.find(name);
		shard.lock.release();
		return existing >= 0 ? SymbolId.fromInt(existing) : SymbolId.NONE;
	}

	/** The table's own text of `name` when it is a symbol's, else `name`: for a name made anew that is kept for long. */
	public static function shared(name:String):String {
		var symbol = known(name);
		return symbol.isNone() ? name : symbol.name();
	}

	/** Returns the interned `String` for `id`, using a lock-free fast path. */
	public static inline function nameOf(id:SymbolId):String {
		var raw = id.toInt();
		var name = raw >= 0 && raw < FAST_SIZE ? fastNames[raw] : slowNameOf(raw);
		return name != null ? name : missingSymbol(raw);
	}

	/** Moves the tables names are found by out of the heap (`ColdArena`): called by a waiting server, when no other thread runs. */
	public static function keepCold():Void
		for (shard in shards)
			shard.byName.keepCold();

	/** Number of interned symbols currently in the table, including `SymbolId.NONE` (`0`). */
	public static function count():Int {
		allocLock.acquire();
		var current = symbolCount;
		allocLock.release();
		return current;
	}

	static function slowNameOf(raw:Int):Null<String> {
		if (raw < FAST_SIZE)
			return null;
		var overflowId = raw - FAST_SIZE, ci = overflowId >> CHUNK_BITS;
		if (ci >= chunks.length)
			return null;
		var chunk = chunks[ci];
		return chunk == null ? null : chunk[overflowId & CHUNK_MASK];
	}

	static function missingSymbol(raw:Int):String
		throw new InternalError('No interned symbol $raw');
}

/** Two symbols, as a map's key. */
private struct SymbolPair implements Hashable {
	public final left:Int;
	public final right:Int;
}

private class SymbolPairShard {
	public final lock = new Mutex();
	public final byPair:Map<SymbolPair, Int> = [];

	public function new() {}
}

/** Finds symbols by their names, which `SymbolTable` holds by id. */
private class SymbolNames extends NameIndex {
	function text(number:Int):String
		return SymbolTable.nameOf(SymbolId.fromInt(number));
}

private class SymbolShard {
	public final lock = new Mutex();
	public final byName = new SymbolNames();

	public function new() {}

	/**
	 * Takes `lock`. A lookup holds it for one map read and the shards keep the workers apart, so it is nearly always free: taking it
	 * without waiting first skips what a wait tells the collector before and after.
	 */
	public inline function hold():Void
		if (!lock.tryAcquire())
			lock.acquire();
}

/**
 * Zero-overhead map keyed by `SymbolId`, backed by `Map<Int, V>` so lookups hash and compare
 * unboxed integer ids rather than `String` contents.
 */
abstract SymbolMap<V>(Map<Int, V>) {
	public inline function new() {
		this = new Map<Int, V>();
	}

	@:arrayAccess
	public inline function get(key:SymbolId):Null<V>
		return this.get(key.toInt());

	public inline function set(key:SymbolId, value:V):Void
		this.set(key.toInt(), value);

	@:arrayAccess
	public inline function arrayWrite(key:SymbolId, value:V):V {
		this.set(key.toInt(), value);
		return value;
	}

	public inline function exists(key:SymbolId):Bool
		return this.exists(key.toInt());

	public inline function remove(key:SymbolId):Bool
		return this.remove(key.toInt());

	public inline function clear():Void
		this.clear();

	public inline function copy():SymbolMap<V>
		return cast this.copy();

	public inline function isEmpty():Bool {
		return this.size() == 0;
	}

	public inline function keys():SymbolKeyIterator
		return new SymbolKeyIterator(this.keys());

	public inline function iterator():Iterator<V>
		return this.iterator();

	public inline function keyValueIterator():SymbolKeyValueIterator<V>
		return new SymbolKeyValueIterator<V>(this.keyValueIterator());
}

final class SymbolKeyIterator {
	final inner:Iterator<Int>;

	public inline function new(inner:Iterator<Int>)
		this.inner = inner;

	public inline function hasNext():Bool
		return inner.hasNext();

	public inline function next():SymbolId
		return SymbolId.fromInt(inner.next());
}

final class SymbolKeyValueIterator<V> {
	final inner:KeyValueIterator<Int, V>;

	public inline function new(inner:KeyValueIterator<Int, V>)
		this.inner = inner;

	public inline function hasNext():Bool
		return inner.hasNext();

	public inline function next():{key:SymbolId, value:V} {
		var entry = inner.next();
		return {key: SymbolId.fromInt(entry.key), value: entry.value};
	}
}
