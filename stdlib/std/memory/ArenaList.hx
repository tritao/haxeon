package std.memory;

import std.bytes.Bytes;
import std.memory.Arena;
import std.memory.Arena.outsideView;

/**
 * A growing list of flat values in an `Arena`, which `arena.list<T>(capacity)` makes: numbers, Bools, or structs whose fields are
 * all flat.
 *
 * `push` past the capacity allocates twice as much from the arena and copies the values there, so on native targets a list takes
 * nothing from the collector's heap, and everything it does is `@:noGc`. Its memory is given back with the arena's.
 *
 * The list's length and place are in the arena too, and the value passed around only says where: every copy is the same list, and
 * a function given one may push to it. An index outside the list throws.
 *
 * Growing leaves the old storage to the arena until its next `reset`, or a `restore` to a mark saved before the list was made: at
 * most as much again as the list holds. A list made before `save` must not grow before the `restore`, which would give back its new
 * storage. A capacity that is enough from the start avoids both.
 *
 * A borrowed view (`@:borrowedView`), as `ArenaSlice` is: it stays in locals, arguments and results, and reading one after its
 * arena's `reset`, `trim` or `dispose` is an error (E1037) where the compiler sees the call.
 */
@:borrowedView
abstract ArenaList<T>(ArenaListView) {
	/** The number of values. */
	public var length(get, never):Int;

	/** How many values the list holds before it has to grow. */
	public var capacity(get, never):Int;

	@:noGc internal inline function new(view:ArenaListView)
		this = view;

	@:noGc inline function get_length():Int
		return this.load(ArenaListView.LENGTH);

	@:noGc inline function get_capacity():Int
		return this.load(ArenaListView.CAPACITY);

	/** Whether there are no values. */
	@:noGc public inline function isEmpty():Bool
		return get_length() == 0;

	/** Adds `value` at the end, first moving the values to twice the room when there is none left. */
	@:noGc public function push(value:T):Void {
		var count = get_length();
		if (count == get_capacity())
			grow(count);
		this.values().setStruct<T>(this.load(ArenaListView.OFFSET) + count * Bytes.sizeOf<T>(), value);
		this.store(ArenaListView.LENGTH, count + 1);
	}

	/** Removes the last value and gives it; an empty list throws. */
	@:noGc public function pop():T {
		var last = get_length() - 1;
		if (last < 0)
			emptyList();
		this.store(ArenaListView.LENGTH, last);
		return this.values().getStruct<T>(this.load(ArenaListView.OFFSET) + last * Bytes.sizeOf<T>());
	}

	/** The value at `index`. A loop over many reads them faster from `asSlice()`. */
	@:noGc public inline function get(index:Int):T {
		if (index < 0 || index >= get_length())
			outsideView();
		return this.values().getStruct<T>(this.load(ArenaListView.OFFSET) + index * Bytes.sizeOf<T>());
	}

	/** Sets the value at `index`, one the list has, to `value`. */
	@:noGc public inline function set(index:Int, value:T):Void {
		if (index < 0 || index >= get_length())
			outsideView();
		this.values().setStruct<T>(this.load(ArenaListView.OFFSET) + index * Bytes.sizeOf<T>(), value);
	}

	/** Removes every value, keeping the room. */
	@:noGc public inline function clear():Void
		this.store(ArenaListView.LENGTH, 0);

	/**
	 * The values, to read and write in place. The slice has the length the list has now, and stays over the storage the list has
	 * now: once the list has grown, neither sees what is written to the other.
	 */
	@:noGc public inline function asSlice():ArenaSlice<T>
		return ArenaSlice<T>(this.values(), this.load(ArenaListView.OFFSET), get_length());

	/** Moves the `count` values to twice the room, or to `LEAST` from none. */
	@:noGc function grow(count:Int):Void {
		var stride = Bytes.sizeOf<T>(), room = count == 0 ? ArenaListView.LEAST : count << 1;
		if (count > 0x3FFFFFFF || room > 0x7FFFFFFF / stride)
			tooLong(count);
		var from = this.values(), start = this.load(ArenaListView.OFFSET);
		var at = this.arena.place(room * stride, Bytes.alignOf<T>()), chunk = this.arena.current;
		this.arena.chunks[chunk].blit(at, from, start, count * stride);
		this.move(room, chunk, at);
	}
}

/** Where an `ArenaList`'s header lies in its arena: the list is one of these, a struct, so making one makes no object. */
@:borrowedView
struct ArenaListView {
	/** The words of the header: the count of values, the room, and the storage's chunk and place in it. */
	internal static inline final LENGTH = 0;
	internal static inline final CAPACITY = 1;
	internal static inline final CHUNK = 2;
	internal static inline final OFFSET = 3;

	/** How many words the header has. */
	internal static inline final HEADER = 4;

	/** The room a list without any grows to. */
	internal static inline final LEAST = 8;

	/** The arena the list grows in. */
	internal final arena:Arena;

	/** The index in the arena of the chunk the header lies in. */
	internal final chunk:Int;

	/** Where in that chunk the header starts. */
	internal final offset:Int;

	@:noGc internal function new(arena:Arena, chunk:Int, offset:Int) {
		this.arena = arena;
		this.chunk = chunk;
		this.offset = offset;
	}

	/** Word `word` of the header. */
	@:noGc internal inline function load(word:Int):Int
		return arena.chunks[chunk].getInt32(offset + word * 4);

	/** Sets word `word` of the header. */
	@:noGc internal inline function store(word:Int, value:Int):Void
		arena.chunks[chunk].setInt32(offset + word * 4, value);

	/** The chunk the values lie in. */
	@:noGc internal inline function values():Bytes
		return arena.chunks[load(CHUNK)];

	/** The list's storage is the room for `capacity` values at `offset` of chunk `chunk` from now on. */
	@:noGc internal function move(capacity:Int, chunk:Int, offset:Int):Void {
		store(CAPACITY, capacity);
		store(CHUNK, chunk);
		store(OFFSET, offset);
	}
}

@:noReturn @:noGc internal function emptyList():Void
	throw Exception("the arena list is empty");

@:noReturn @:noGc internal function tooLong(count:Int):Void
	throw Exception('an arena list of $count values cannot grow');
