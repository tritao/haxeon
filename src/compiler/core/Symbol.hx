package compiler.core;

import runtime.memory.MemoryFence;
import std.Hashing;
import std.thread.Mutex;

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
 *
 * Finding a name met before (`intern`, `known`) takes no lock either. Each shard reads a `SymbolSlots` table whose size never
 * changes and whose slots only go from empty to taken; a thread adding a name holds the shard's lock, and `MemoryFence` puts
 * the name before the slot that gives its id, and a new table's slots before the table. A reader reaches each through what it
 * read before (table, slot, name), an order every processor keeps, so it needs no fence of its own. A table that was replaced
 * stays as it was for whoever still reads it, until the collector takes it.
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
	static final fastNames:Array<Null<String>> = {var names: Array<Null<String>> = [""];
	names.resize(FAST_SIZE);
	names;
	};

	@:processWide("interned symbol names beyond FAST_SIZE by id: chunks never move once allocated")
	static final chunks:Array<Null<Array<Null<String>>>> = {var slots: Array<Null<Array<Null<String>>>> = [];
	slots.resize(1 << 11);
	slots;
	};

	@:processWide("number of interned symbols including NONE (0), written under allocLock")
	static var symbolCount = 1;

	static inline function shardOf(name:String):SymbolShard {
		var len = name.byteLength();
		var h = len;
		if (len > 0) {
			h = h * 31 + name.utf8Bytes().get(0);
			h = h * 31 + name.utf8Bytes().get(len - 1);
			h = h * 31 + name.utf8Bytes().get(len >>> 1);
		}
		h ^= h >>> 8;
		return shards[h & (SHARD_COUNT - 1)];
	}

	/** Interns `name` and returns its process-wide `SymbolId`. Returns `SymbolId.NONE` for `""`. */
	public static function intern(name:String):SymbolId {
		if (name.isEmpty())
			return SymbolId.NONE;
		var shard = shardOf(name),
			hash = SymbolSlots.hashOf(name),
			existing = shard.table.find(name, hash);
		return SymbolId.fromInt(existing >= 0 ? existing : add(shard, name, hash));
	}

	/** Numbers `name`, which `intern` did not find, unless another thread has since. */
	static function add(shard:SymbolShard, name:String, hash:Int):Int {
		shard.hold();
		var existing = shard.table.find(name, hash);
		if (existing >= 0) {
			shard.lock.release();
			return existing;
		}
		allocLock.acquire();
		var id = symbolCount;
		if (id < FAST_SIZE) {
			fastNames[id] = name;
		} else {
			var overflowId = id - FAST_SIZE, ci = overflowId >> CHUNK_BITS;
			var chunk = chunks[ci];
			if (chunk == null) {
				// This limit is well within the ids a slot of `SymbolSlots` holds.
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
		shard.add(hash, id);
		shard.lock.release();
		return id;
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
		var existing = shardOf(name).table.find(name, SymbolSlots.hashOf(name));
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

	/**
	 * Moves the tables names are found by, and the names' characters, out of the heap (`ColdArena`): called by a waiting server,
	 * when no other thread runs.
	 */
	public static function keepCold():Void {
		for (shard in shards)
			shard.keepCold();
		if (compiler.core.ColdArena.active() != null)
			for (id in 1...count()) {
				var name = nameOf(SymbolId.fromInt(id));
				compiler.core.ColdArena.keepText(name);
			}
	}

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

/**
 * The ids of a shard's names, by name: one Int per slot, 0 while empty, else the id plus 1 and, above it, eight bits of the name's
 * hash, so nearly every other name is passed over without reading it. It is at most two thirds full, so a probe ends.
 */
private class SymbolSlots {
	static inline final ID_BITS = 24;
	static inline final ID_MASK = (1 << ID_BITS) - 1;

	/** A power of two of them, never resized: a shard that needs more makes another table. */
	final slots:IntColumn;

	public function new(slots:IntColumn)
		this.slots = slots;

	public static function ofSize(size:Int):SymbolSlots {
		var slots = new IntColumn();
		slots.resize(size);
		return new SymbolSlots(slots);
	}

	public static inline function hashOf(name:String):Int {
		var mixed = Hashing.hash(name) * -1640531535;
		return mixed ^ (mixed >>> 16);
	}

	/** The id of `name`, whose hash is `hash`, or -1. Takes no lock. */
	public function find(name:String, hash:Int):Int {
		var mask = slots.length - 1, at = hash & mask, tag = hash >>> ID_BITS;
		while (true) {
			var slot = slots[at];
			if (slot == 0)
				return -1;
			if (slot >>> ID_BITS == tag) {
				var id = (slot & ID_MASK) - 1;
				if (SymbolTable.nameOf(SymbolId.fromInt(id)) == name)
					return id;
			}
			at = at + 1 & mask;
		}
	}

	/** Whether `count` names are all these slots take. */
	public inline function isFull(count:Int):Bool
		return (count + 1) * 3 > slots.length * 2;

	/** Takes an empty slot for `id`, whose name has hash `hash`. */
	public inline function add(hash:Int, id:Int):Void
		put(hash & ~ID_MASK | id + 1, hash);

	/** A table of twice the slots holding what this one does. */
	public function grown():SymbolSlots {
		var table = ofSize(slots.length << 1);
		for (at in 0...slots.length) {
			var slot = slots[at];
			if (slot != 0)
				table.put(slot, hashOf(SymbolTable.nameOf(SymbolId.fromInt((slot & ID_MASK) - 1))));
		}
		return table;
	}

	function put(slot:Int, hash:Int):Void {
		var mask = slots.length - 1, at = hash & mask;
		while (slots[at] != 0)
			at = at + 1 & mask;
		slots[at] = slot;
	}

	/** Moves the slots out of the heap (`ColdArena`), freeing the block they were in: only when no other thread runs. */
	public inline function keepCold():Void
		slots.keepCold();
}

private class SymbolShard {
	static inline final FIRST_SLOTS = 16;

	/** Held to add a name, not to find one. */
	public final lock = new Mutex();

	/** Read without `lock`; written, the table or its slots, only under it. */
	public var table = SymbolSlots.ofSize(FIRST_SLOTS);

	var count = 0;

	public function new() {}

	/** Gives `id`, whose name has hash `hash` and is already in the table of names, to the slots. The caller holds `lock`. */
	public function add(hash:Int, id:Int):Void {
		var next = table;
		if (next.isFull(count)) {
			next = next.grown();
			next.add(hash, id);
			MemoryFence.full();
			table = next;
		} else {
			MemoryFence.full();
			next.add(hash, id);
		}
		count++;
	}

	/** Moves the slots out of the heap, when no other thread runs. */
	public inline function keepCold():Void
		table.keepCold();

	/**
	 * Takes `lock`. It is held only to add a name and the shards keep the workers apart, so it is nearly always free: taking it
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
