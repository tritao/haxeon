package compiler.query;

import compiler.query.QueryStore.QueryNames;
import haxe.io.Bytes;

/**
 * Store identity matching helpers (exact and layered `--query-store-base` prefix matching).
 */
class QueryStoreIdentity {
	/** Whether `storedIdentity` matches `expected`, either exactly or as a base-store prefix when `prefixMatch` is set. */
	public static inline function matchesIdentity(expected:String, storedIdentity:String, prefixMatch:Bool):Bool
		return prefixMatch ? StringTools.startsWith(storedIdentity, expected) : storedIdentity == expected;

	/**
	 * Reads the identity string stored at the start of a query store segment without loading its memos, or returns null when
	 * `bytes` is not a readable segment of this version.
	 */
	public static function readIdentity(bytes:Bytes):Null<String> {
		try {
			var input = QueryStore.QueryStoreReader.open(bytes);
			if (input == null)
				return null;
			var header = input.header;
			if (header.length != 2 || header[1] < 1 || header[1] > header[0])
				return null;
			return input.text();
		} catch (_:QueryStore.StoreUnreadable) {
			return null;
		} catch (_:compiler.core.InternalError) {
			return null;
		}
	}
}

/**
 * Segment-scoped name table deduplication for `QueryStoreWriter`: assigns each distinct string one dense index and caches
 * key-to-name-index mappings per `QueryNames` so each key's name is resolved at most once per segment.
 */
class NameTableWriter {
	final nameIds:Map<String, Int> = [];

	@:allow(compiler.query)
	final names:Array<String> = [];

	/** By `QueryNames`, the name-table index + 1 of each key already written (`writeNamed`); 0 until written. */
	final written = new haxe.ds.ObjectMap<QueryNames, Array<Int>>();

	@:allow(compiler.query)
	function new() {}

	/** Returns the dense name-table index for `value`, interning it on first sight. */
	@:allow(compiler.query)
	function idOf(value:String):Int {
		var id = nameIds.get(value);
		if (id == null) {
			id = names.length;
			nameIds.set(value, id);
			names.push(value);
		}
		return id;
	}

	/** Returns the dense name-table index for `key` in `names`, resolving `nameOf` and interning once per key per segment. */
	@:allow(compiler.query)
	function idOfNamed(names:QueryNames, key:Int, nameOf:Int->String):Int {
		if (key < 0)
			return idOf(nameOf(key));
		var ids = written.get(names);
		if (ids == null) {
			ids = [];
			written.set(names, ids);
		}
		var known = key < ids.length ? ids[key] : 0;
		if (known != 0)
			return known - 1;
		var id = idOf(nameOf(key));
		if (key >= ids.length) {
			var old = ids.length;
			ids.resize(key + 1);
			for (i in old...key)
				ids[i] = 0;
		}
		ids[key] = id + 1;
		return id;
	}
}

/**
 * Segment-scoped name table reader for `QueryStoreReader`: decodes UTF-8 strings from the trailer lazily on first access and
 * caches `QueryNames` resolution per segment so each name is resolved at most once per `QueryNames`.
 */
class NameTableReader {
	final source:Bytes;

	/** Where each name of the name table starts, after its size; each is made a string when first read (`decoded`). */
	final nameStarts:Array<Int>;

	final decoded:Array<Null<String>>;

	/** By `QueryNames`, what each name denotes once asked (`resolve`), plus two (it may be -1); 0 until then. */
	final resolved = new haxe.ds.ObjectMap<QueryNames, Array<Int>>();

	@:allow(compiler.query)
	final count:Int;

	@:allow(compiler.query)
	function new(source:Bytes, nameStarts:Array<Int>) {
		this.source = source;
		this.nameStarts = nameStarts;
		this.count = nameStarts.length;
		decoded = [for (_ in 0...nameStarts.length) null];
	}

	/** Name `index` of the name table, made a string the first time. */
	@:allow(compiler.query)
	function name(index:Int):String {
		var known = decoded[index];
		if (known != null)
			return known;
		var at = nameStarts[index], made = source.getString(at, source.getInt32(at - 4));
		decoded[index] = made;
		return made;
	}

	/** What name `index` denotes to `names`, asked of it once per name in this segment. */
	@:allow(compiler.query)
	function resolve(names:QueryNames, index:Int):Int {
		var ids = resolved.get(names);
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
}
