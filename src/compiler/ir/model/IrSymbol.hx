package compiler.ir.model;

import compiler.core.InternalError;
import sys.thread.Mutex;

/**
 * A name the IR refers to, such as a call's target, interned: one `IrSymbol` per name, so references compare by identity and
 * a table about symbols is an array indexed by `id`. A symbol exists before what it names is defined; a call may name a
 * runtime native or a helper a later pass generates.
 *
 * Ids are dense and given in the order names are first seen in the process, so they may index tables but must never decide
 * the order of anything a compile writes: iterate in program order and look up by id.
 */
@:lifetime(permanent)
@:nullSafety(Strict)
final class IrSymbol {
	static inline final CHUNK_BITS = 10;
	static inline final CHUNK_SIZE = 1 << CHUNK_BITS;
	static inline final SHARD_BITS = 5;
	static inline final SHARD_COUNT = 1 << SHARD_BITS;

	@:processWide("guards allocating new symbol chunks across shards")
	static final chunkLock = new Mutex();

	@:processWide("guards function-key numbering (`functionKey`)")
	static final functionKeyLock = new Mutex();

	/**
	 * The interned symbols by id, in chunks: the outer array is made at its full length and a chunk never moves once made, so
	 * `at`, which every read of a body's names goes through, needs no lock. An id reaches a reader only after `of` stored it.
	 */
	@:processWide("interned names, by id: the chunks only fill")
	static final chunks:Array<Null<Array<Null<IrSymbol>>>> = [for (_ in 0...1 << 16) null];

	@:processWide("next chunk index to allocate, written under chunkLock")
	static var nextChunk = 0;

	@:processWide("sharded interning tables so parallel IR generation and passes do not contend on one global map/lock")
	static final shards:Array<IrSymbolShard> = [for (_ in 0...SHARD_COUNT) new IrSymbolShard()];

	public final id:Int;
	public final name:String;

	/** The dense number of this name among the names of functions (`functionKey`); -1 before one is given. */
	var knownFunctionKey = -1;

	@:processWide("how many names of functions are numbered (`functionKey`), written under functionKeyLock")
	static var functionKeys = 0;

	@:processWide("the names of functions by their number (`functionKey`): the list only grows")
	static final byFunctionKey:Array<IrSymbol> = [];

	function new(id:Int, name:String) {
		this.id = id;
		this.name = name;
	}

	static inline function shardOf(name:String):IrSymbolShard {
		var len = name.length;
		var h = len;
		if (len > 0) {
			h = h * 31 + StringTools.fastCodeAt(name, 0);
			h = h * 31 + StringTools.fastCodeAt(name, len - 1);
			h = h * 31 + StringTools.fastCodeAt(name, len >>> 1);
		}
		h ^= h >>> 8;
		return shards[h & (SHARD_COUNT - 1)];
	}

	/** The symbol for `name`, made the first time the name is seen. */
	public static function of(name:String):IrSymbol {
		var shard = shardOf(name);
		shard.lock.acquire();
		var symbol = shard.byName.get(name);
		if (symbol == null) {
			var chunk = shard.chunk;
			if (chunk == null || shard.chunkNext == CHUNK_SIZE) {
				chunkLock.acquire();
				var chunkIndex = nextChunk;
				if (chunkIndex >= chunks.length) {
					chunkLock.release();
					shard.lock.release();
					throw new InternalError('More than ${chunks.length * CHUNK_SIZE} IR symbols');
				}
				var made:Array<Null<IrSymbol>> = [];
				// A slot is null until `of` gives its id.
				made.resize(CHUNK_SIZE);
				chunks[chunkIndex] = made;
				nextChunk = chunkIndex + 1;
				chunkLock.release();
				shard.chunk = made;
				shard.chunkBase = chunkIndex << CHUNK_BITS;
				shard.chunkNext = 0;
				chunk = made;
			}
			var localIndex = shard.chunkNext++, id = shard.chunkBase + localIndex;
			symbol = new IrSymbol(id, name);
			chunk[localIndex] = symbol;
			shard.byName.set(name, symbol);
		}
		shard.lock.release();
		return symbol;
	}

	/** The symbol with id `id`, which must be one `of` has given. */
	public static function at(id:Int):IrSymbol {
		var chunk = chunks[id >> CHUNK_BITS];
		var symbol = chunk == null ? null : chunk[id & (CHUNK_SIZE - 1)];
		if (symbol == null)
			throw new InternalError('No IR symbol $id');
		return symbol;
	}

	/**
	 * A dense number for this name as the name of a function, given the first time a table keyed by function asks for it: the
	 * stages' memos (`IrStageQueries`) are columns by this number, which counts only the names of functions, not every name the
	 * IR refers to.
	 */
	public inline function functionKey():Int
		return knownFunctionKey >= 0 ? knownFunctionKey : giveFunctionKey();

	function giveFunctionKey():Int {
		functionKeyLock.acquire();
		if (knownFunctionKey < 0) {
			knownFunctionKey = functionKeys++;
			byFunctionKey.push(this);
		}
		functionKeyLock.release();
		return knownFunctionKey;
	}

	/** The number `functionKey` gave this name, or -1 when none was asked for: no function was keyed by it. */
	public inline function givenFunctionKey():Int
		return knownFunctionKey;

	/** The symbol for `name` when the name was seen, else null: unlike `of`, it interns nothing. */
	public static function known(name:String):Null<IrSymbol> {
		var shard = shardOf(name);
		shard.lock.acquire();
		var symbol = shard.byName.get(name);
		shard.lock.release();
		return symbol;
	}

	/** How many names of functions are numbered (`functionKey`): every number given so far is below it. */
	public static function functionKeysGiven():Int {
		functionKeyLock.acquire();
		var count = functionKeys;
		functionKeyLock.release();
		return count;
	}

	/** The symbol whose `functionKey` is `key`. */
	public static function ofFunctionKey(key:Int):IrSymbol {
		functionKeyLock.acquire();
		var symbol = byFunctionKey[key];
		functionKeyLock.release();
		return symbol;
	}

	public function toString():String
		return name;
}

@:nullSafety(Strict)
private class IrSymbolShard {
	public final lock = new Mutex();
	public final byName:Map<String, IrSymbol> = [];
	public var chunk:Null<Array<Null<IrSymbol>>> = null;
	public var chunkBase = 0;
	public var chunkNext = 0;

	public function new() {}
}
