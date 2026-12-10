package compiler.core;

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
@:nullSafety(Strict)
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
@:nullSafety(Strict)
class SymbolTable {
	static inline final FAST_SIZE = 4096;
	static inline final CHUNK_BITS = 12;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;
	static inline final CHUNK_MASK = CHUNK_SIZE - 1;

	@:processWide("guards symbol interning across parallel compiler workers")
	static final lock = new Mutex();

	@:processWide("interned strings by text, guarded by lock; table only grows")
	static final byName:Map<String, Int> = ["" => 0];

	@:processWide("first 4096 interned symbol names for single-load lock-free lookup; slot 0 is NONE (empty string)")
	static final fastNames:Array<Null<String>> = [for (i in 0...FAST_SIZE) i == 0 ? "" : null];

	@:processWide("interned symbol names beyond FAST_SIZE by id: chunks never move once allocated")
	static final chunks:Array<Null<Array<Null<String>>>> = [for (_ in 0...1 << 11) null];

	@:processWide("number of interned symbols including NONE (0), written under lock")
	static var symbolCount = 1;

	/** Interns `name` and returns its process-wide `SymbolId`. Returns `SymbolId.NONE` for `""`. */
	public static function intern(name:String):SymbolId {
		if (name.length == 0)
			return SymbolId.NONE;
		lock.acquire();
		var existing = byName.get(name);
		if (existing != null) {
			lock.release();
			return SymbolId.fromInt(existing);
		}
		var id = symbolCount;
		if (id < FAST_SIZE) {
			fastNames[id] = name;
		} else {
			var overflowId = id - FAST_SIZE, ci = overflowId >> CHUNK_BITS;
			var chunk = chunks[ci];
			if (chunk == null) {
				if (ci >= chunks.length) {
					lock.release();
					throw new InternalError('More than ${FAST_SIZE + chunks.length * CHUNK_SIZE} interned symbols');
				}
				chunk = [];
				chunk.resize(CHUNK_SIZE);
				chunks[ci] = chunk;
			}
			chunk[overflowId & CHUNK_MASK] = name;
		}
		byName.set(name, id);
		symbolCount = id + 1;
		lock.release();
		return SymbolId.fromInt(id);
	}

	/**
	 * Looks up `name` without interning it.
	 * Returns `SymbolId.NONE` if `name` is `""` or has not been interned yet.
	 */
	public static function known(name:String):SymbolId {
		if (name.length == 0)
			return SymbolId.NONE;
		lock.acquire();
		var existing = byName.get(name);
		lock.release();
		return existing != null ? SymbolId.fromInt(existing) : SymbolId.NONE;
	}

	/** Returns the interned `String` for `id`, using a lock-free fast path. */
	public static inline function nameOf(id:SymbolId):String {
		var raw = id.toInt();
		var name = raw >= 0 && raw < FAST_SIZE ? fastNames[raw] : slowNameOf(raw);
		return name != null ? name : missingSymbol(raw);
	}

	/** Number of interned symbols currently in the table, including `SymbolId.NONE` (`0`). */
	public static function count():Int {
		lock.acquire();
		var current = symbolCount;
		lock.release();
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

/**
 * Zero-overhead map keyed by `SymbolId`, backed by `Map<Int, V>` so lookups hash and compare
 * unboxed integer ids rather than `String` contents.
 */
@:nullSafety(Strict)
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
		#if haxeon
		return this.size() == 0;
		#else
		return !this.keys().hasNext();
		#end
	}

	public inline function keys():SymbolKeyIterator
		return new SymbolKeyIterator(this.keys());

	public inline function iterator():Iterator<V>
		return this.iterator();

	public inline function keyValueIterator():SymbolKeyValueIterator<V>
		return new SymbolKeyValueIterator<V>(this.keyValueIterator());
}

@:nullSafety(Strict)
final class SymbolKeyIterator {
	final inner:Iterator<Int>;

	public inline function new(inner:Iterator<Int>)
		this.inner = inner;

	public inline function hasNext():Bool
		return inner.hasNext();

	public inline function next():SymbolId
		return SymbolId.fromInt(inner.next());
}

@:nullSafety(Strict)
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
