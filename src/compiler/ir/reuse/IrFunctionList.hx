package compiler.ir.reuse;

import compiler.core.InternalError;
import compiler.ir.IrFunction;

/**
 * A list of functions a session keeps from one build to the next, by place or by key (what a stage was given last, what a walk
 * settled), used as an array is. Most of these lists hold the same functions in the same order: a stage changes few. So a list
 * is made of pages, and between builds (`share`) equal pages of all of them become one. A write to a page others may hold copies
 * it first: an edit's build writes a few pages of each list, and reads cost one load more than an array's.
 */
abstract IrFunctionList(IrFunctionPages) {
	public var length(get, never):Int;

	public inline function new()
		this = new IrFunctionPages();

	inline function get_length():Int
		return this.length;

	@:arrayAccess
	public inline function get(index:Int):Null<IrFunction>
		return this.get(index);

	/** Sets entry `index`; one at or past the end lengthens the list, the entries between made null. */
	@:arrayAccess
	public inline function set(index:Int, fn:Null<IrFunction>):Null<IrFunction> {
		this.set(index, fn);
		return fn;
	}

	/** Entry `index` of a list that holds a function at every place. */
	public inline function at(index:Int):IrFunction
		return this.at(index);

	public inline function push(fn:Null<IrFunction>):Void
		this.set(this.length, fn);

	/** The first place from `from` on where the list and `functions`, as long as it, hold different functions, or -1. */
	public inline function nextDifference(functions:Array<IrFunction>, from:Int):Int
		return this.nextDifference(functions, from);

	/** Makes the list `length` long; new entries are null. */
	public inline function resize(length:Int):Void
		this.resize(length);

	/** Puts `fn` before entry `at`. */
	public inline function insert(at:Int, fn:IrFunction):Void
		this.insert(at, fn);

	/** Takes entry `at` out. */
	public inline function removeAt(at:Int):Void
		this.removeAt(at);

	/** `functions`, with the pages of `last` that hold the same and that `last` may not write. */
	public static function of(functions:Array<IrFunction>, last:Null<IrFunctionList>):IrFunctionList {
		var list = new IrFunctionList();
		list.assign(functions, last);
		return list;
	}

	/** Makes the list hold `functions`. A list told of itself keeps the pages that do not change. */
	public inline function assign(functions:Array<IrFunction>, last:Null<IrFunctionList>):Void
		this.assign(functions, cast last);

	/** Copies the first `count` entries of this list into `target`, resizing or truncating `target` to `count`. */
	public inline function copyInto(target:Array<IrFunction>, count:Int):Void
		this.copyInto(target, count);

	/** Takes the pages written since the last call from `pool` where it has an equal one, and gives it the others. */
	public inline function share(pool:IrFunctionPagePool):Void
		this.share(pool);
}

/** The pages written since they were last shared, of every list, by the functions they hold: used for one round of `share`. */
class IrFunctionPagePool {
	final byHash:Map<Int, Array<Array<Null<IrFunction>>>> = [];

	public function new() {}

	/** The page to hold for `page`: an equal one given before, or itself. */
	public function shared(page:Array<Null<IrFunction>>):Array<Null<IrFunction>> {
		var hash = 0;
		for (fn in page)
			hash = hash * 31 + (fn == null ? 0 : fn.version);
		var known = byHash.get(hash);
		if (known == null) {
			byHash.set(hash, [page]);
			return page;
		}
		for (candidate in known)
			if (candidate == page || same(candidate, page))
				return candidate;
		known.push(page);
		return page;
	}

	static function same(left:Array<Null<IrFunction>>, right:Array<Null<IrFunction>>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}
}

private class IrFunctionPages {
	static inline final SHIFT = 6;
	static inline final SIZE = 1 << SHIFT;

	public var length = 0;

	/** Pages of `SIZE` entries, but for the last; an insertion lengthens one, to twice that at most, and a removal shortens one. */
	var pages:Array<Array<Null<IrFunction>>> = [];

	/** The place of each page's first entry once some page before the last is not `SIZE` long; null while none is. */
	var starts:Null<Array<Int>> = null;

	/** By page, whether this list alone holds it, and may write it. */
	var own:Array<Bool> = [];

	/** Whether a page is this list's own. */
	var written = false;

	public function new() {}

	public inline function get(index:Int):Null<IrFunction> {
		if (index < 0 || index >= length)
			throw outside(index);
		return starts == null ? pages[index >> SHIFT][index & SIZE - 1] : moved(index);
	}

	public function at(index:Int):IrFunction {
		var fn = get(index);
		if (fn == null)
			throw new InternalError('A list of functions has none at $index');
		return fn;
	}

	/** A page at a time: every stage of a build compares the whole program with what it had last. */
	public function nextDifference(functions:Array<IrFunction>, from:Int):Int {
		if (from >= length)
			return -1;
		var page = pageOf(from), place = from - startOf(page), index = from;
		while (page < pages.length) {
			var held = pages[page], count = held.length;
			while (place < count) {
				if (held[place] != functions[index])
					return index;
				place++;
				index++;
			}
			place = 0;
			page++;
		}
		return -1;
	}

	function moved(index:Int):Null<IrFunction> {
		var page = pageOf(index);
		return pages[page][index - startOf(page)];
	}

	/** The page that holds entry `index`: the one that would without insertions, or one near it. */
	function pageOf(index:Int):Int {
		var page = index >> SHIFT, starts = this.starts;
		if (starts == null)
			return page;
		if (page >= starts.length)
			page = starts.length - 1;
		while (starts[page] > index)
			page--;
		while (page + 1 < starts.length && starts[page + 1] <= index)
			page++;
		return page;
	}

	inline function startOf(page:Int):Int {
		var starts = this.starts;
		return starts == null ? page << SHIFT : starts[page];
	}

	function writable(page:Int):Array<Null<IrFunction>> {
		if (own[page])
			return pages[page];
		var copy = pages[page].copy();
		pages[page] = copy;
		own[page] = true;
		written = true;
		return copy;
	}

	public function set(index:Int, fn:Null<IrFunction>):Void {
		if (index >= length)
			resize(index + 1);
		else if (index < 0)
			throw outside(index);
		var page = pageOf(index), place = index - startOf(page);
		if (pages[page][place] != fn)
			writable(page)[place] = fn;
	}

	public function resize(required:Int):Void {
		if (required < 0)
			throw outside(required);
		while (length < required) {
			var last = pages.length - 1, room = last < 0 ? 0 : SIZE - pages[last].length;
			if (room > 0) {
				var added = required - length < room ? required - length : room, page = writable(last);
				page.resize(page.length + added);
				length += added;
			} else {
				var page:Array<Null<IrFunction>> = [];
				page.reserve(SIZE);
				if (starts != null)
					starts.push(length);
				pages.push(page);
				own.push(true);
				written = true;
			}
		}
		while (length > required) {
			var last = pages.length - 1, start = startOf(last);
			if (start >= required) {
				dropPage(last);
				length = start;
			} else {
				writable(last).truncate(required - start);
				length = required;
			}
		}
	}

	function dropPage(page:Int):Void {
		pages.splice(page, 1);
		own.splice(page, 1);
		if (starts != null)
			starts.splice(page, 1);
	}

	/** Notes where each page starts, before one of them changes its length. */
	function startsOf():Array<Int> {
		var starts = this.starts;
		if (starts == null) {
			starts = [for (page in 0...pages.length) page << SHIFT];
			this.starts = starts;
		}
		return starts;
	}

	public function insert(at:Int, fn:IrFunction):Void {
		if (at < 0 || at > length)
			throw outside(at);
		if (at == length) {
			set(at, fn);
			return;
		}
		var starts = startsOf(), page = pageOf(at), entries = writable(page);
		entries.insert(at - starts[page], fn);
		length++;
		for (later in page + 1...starts.length)
			starts[later]++;
		if (entries.length == 2 * SIZE) {
			pages.insert(page + 1, entries.slice(SIZE));
			own.insert(page + 1, true);
			starts.insert(page + 1, starts[page] + SIZE);
			entries.truncate(SIZE);
		}
	}

	public function removeAt(at:Int):Void {
		if (at < 0 || at >= length)
			throw outside(at);
		var starts = startsOf(), page = pageOf(at);
		if (pages[page].length == 1)
			dropPage(page);
		else {
			writable(page).splice(at - starts[page], 1);
			page++;
		}
		length--;
		for (later in page...starts.length)
			starts[later]--;
	}

	public function assign(functions:Array<IrFunction>, last:Null<IrFunctionPages>):Void {
		if (last == this) {
			resize(functions.length);
			for (index in 0...functions.length)
				set(index, functions[index]);
			return;
		}
		resize(0);
		var count = functions.length, page = 0, assigned = 0;
		if (last != null && last.starts == null)
			while (page < last.pages.length) {
				var held = last.pages[page], len = held.length;
				if (assigned + len > count || (len < SIZE && assigned + len != count))
					break;
				var place = 0;
				while (place < len && held[place] == functions[assigned + place])
					place++;
				if (place < len) {
					held = held.copy();
					while (place < len) {
						held[place] = functions[assigned + place];
						place++;
					}
					written = true;
					own.push(true);
				} else {
					last.own[page] = false;
					own.push(false);
				}
				pages.push(held);
				assigned += len;
				page++;
			}
		length = assigned;
		resize(count);
		for (index in assigned...count)
			set(index, functions[index]);
	}

	public function copyInto(target:Array<IrFunction>, count:Int):Void {
		if (count > length)
			throw outside(count - 1);
		var existing = target.length;
		if (existing > count)
			target.truncate(count);
		var page = 0, index = 0;
		while (index < count) {
			var held = pages[page++], len = held.length;
			var take = count - index;
			if (len < take)
				take = len;
			if (index + take <= existing) {
				for (p in 0...take)
					target[index + p] = cast held[p];
			} else {
				for (p in 0...take) {
					var pos = index + p, fn:IrFunction = cast held[p];
					if (pos < existing)
						target[pos] = fn;
					else
						target.push(fn);
				}
			}
			index += take;
		}
	}

	public function share(pool:IrFunctionPagePool):Void {
		if (!written)
			return;
		written = false;
		for (page in 0...pages.length)
			if (own[page]) {
				pages[page] = pool.shared(pages[page]);
				own[page] = false;
			}
	}

	function outside(index:Int):InternalError
		return new InternalError('A list of $length functions has no entry $index');
}
