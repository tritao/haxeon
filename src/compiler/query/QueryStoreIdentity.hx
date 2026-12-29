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
	final strings = new compiler.core.StringInterner();

	@:allow(compiler.query)
	var names(get, never):Array<String>;

	inline function get_names():Array<String>
		return strings.names;

	/**
	 * By `QueryNames`, the name-table index + 1 of each key already written (`writeNamed`); 0 until written. In pages made as keys
	 * are met: keys are often symbol ids, and a small segment, as a compilation unit's, names few of those the process has.
	 */
	final written = new haxe.ds.ObjectMap<QueryNames, Array<Null<Array<Int>>>>();

	static inline final WRITTEN_PAGE_BITS = 8;
	static inline final WRITTEN_PAGE_SIZE = 1 << WRITTEN_PAGE_BITS;
	static inline final WRITTEN_PAGE_MASK = WRITTEN_PAGE_SIZE - 1;

	@:allow(compiler.query)
	function new() {}

	/** Returns the dense name-table index for `value`, interning it on first sight. */
	@:allow(compiler.query)
	inline function idOf(value:String):Int
		return strings.intern(value);

	/** Returns the dense name-table index for `key` in `names`, resolving `nameOf` and interning once per key per segment. */
	@:allow(compiler.query)
	function idOfNamed(names:QueryNames, key:Int, nameOf:(Int) -> String):Int {
		if (key < 0)
			return idOf(nameOf(key));
		var pages = written.get(names);
		if (pages == null) {
			pages = [];
			written.set(names, pages);
		}
		var at = key >>> WRITTEN_PAGE_BITS, offset = key & WRITTEN_PAGE_MASK;
		if (at >= pages.length)
			pages.resize(at + 1);
		var page = pages[at];
		if (page == null)
			pages[at] = page = [for (_ in 0...WRITTEN_PAGE_SIZE) 0];
		var known = page[offset];
		if (known != 0)
			return known - 1;
		var id = idOf(nameOf(key));
		page[offset] = id + 1;
		return id;
	}
}

/**
 * Segment-scoped name table reader for `QueryStoreReader`: reads packed `Int32` offsets directly from the trailer's zero-copy
 * slice, materializes UTF-8 strings lazily on first access into on-demand 256-entry pages, and caches `QueryNames` resolution per
 * segment so each name is resolved at most once per `QueryNames`.
 */
class NameTableReader {
	static inline final PAGE_SHIFT = 8;
	static inline final PAGE_SIZE = 1 << PAGE_SHIFT;
	static inline final PAGE_MASK = PAGE_SIZE - 1;

	final source:Bytes;

	/** Byte offset in `source` of the `count + 1` packed little-endian `Int32` offsets relative to `blobAt`. */
	final offsetsAt:Int;

	/** Byte offset in `source` of the contiguous UTF-8 byte blob. */
	final blobAt:Int;

	/** Byte length of the contiguous UTF-8 byte blob. */
	final blobLength:Int;

	/** Two-level lazy page table of decoded strings (`PAGE_SIZE` entries per page), allocated on demand. */
	var decodedPages:Null<Array<Null<Array<Null<String>>>>> = null;

	/** By `QueryNames`, two-level lazy page table of what each name denotes once asked (`resolve`), plus two (0 until then). */
	final resolved = new haxe.ds.ObjectMap<QueryNames, Array<Null<Array<Int>>>>();

	/** 1-entry inline cache for the most recently resolved `QueryNames` (almost always `functionKeys`). */
	var lastResolvedNames:Null<QueryNames> = null;

	var lastResolvedPages:Null<Array<Null<Array<Int>>>> = null;

	@:allow(compiler.query)
	final count:Int;

	final pageCount:Int;

	@:allow(compiler.query)
	function new(source:Bytes, count:Int, offsetsAt:Int, blobAt:Int, blobLength:Int) {
		this.source = source;
		this.count = count;
		this.offsetsAt = offsetsAt;
		this.blobAt = blobAt;
		this.blobLength = blobLength;
		this.pageCount = (count + PAGE_MASK) >> PAGE_SHIFT;
	}

	/** Name `index` of the name table, made a string the first time. */
	@:allow(compiler.query)
	function name(index:Int):String {
		var pages = decodedPages;
		var pageIndex = index >> PAGE_SHIFT;
		var slot = index & PAGE_MASK;
		if (pages != null) {
			var page = pages[pageIndex];
			if (page != null) {
				var known = page[slot];
				if (known != null)
					return known;
			}
		} else {
			pages = [for (_ in 0...pageCount) null];
			decodedPages = pages;
		}
		var page = pages[pageIndex];
		if (page == null) {
			page = [for (_ in 0...PAGE_SIZE) null];
			pages[pageIndex] = page;
		}
		var start = source.getInt32(offsetsAt + (index << 2));
		var end = source.getInt32(offsetsAt + ((index + 1) << 2));
		if (start < 0 || end < start || end > blobLength)
			throw new QueryStore.StoreUnreadable("a query store segment has an invalid name offset");
		var made = source.getString(blobAt + start, end - start);
		page[slot] = made;
		return made;
	}

	/** Returns the two-level resolved page table for `names`, creating it on first use. */
	@:allow(compiler.query)
	function resolvePages(names:QueryNames):Array<Null<Array<Int>>> {
		if (names == lastResolvedNames) {
			var cached = lastResolvedPages;
			if (cached != null)
				return cached;
		}
		var pages = resolved.get(names);
		if (pages == null) {
			pages = [for (_ in 0...pageCount) null];
			resolved.set(names, pages);
		}
		lastResolvedNames = names;
		lastResolvedPages = pages;
		return pages;
	}

	/** What name `index` denotes to `names` using its pre-fetched page table `pages`. */
	@:allow(compiler.query)
	inline function resolveWithPages(names:QueryNames, pages:Array<Null<Array<Int>>>, index:Int):Int {
		var pageIndex = index >> PAGE_SHIFT;
		var slot = index & PAGE_MASK;
		var page = pages[pageIndex];
		var known = page != null ? page[slot] : 0;
		return known != 0 ? known - 2 : resolveSlow(names, pages, pageIndex, slot, index);
	}

	function resolveSlow(names:QueryNames, pages:Array<Null<Array<Int>>>, pageIndex:Int, slot:Int, index:Int):Int {
		var page = pages[pageIndex];
		if (page == null) {
			page = [for (_ in 0...PAGE_SIZE) 0];
			pages[pageIndex] = page;
		}
		var id = names.resolve(name(index));
		page[slot] = id + 2;
		return id;
	}

	/** What name `index` denotes to `names`, asked of it once per name in this segment. */
	@:allow(compiler.query)
	inline function resolve(names:QueryNames, index:Int):Int
		return resolveWithPages(names, resolvePages(names), index);
}
