package runtime.memory;

/**
	`length` elements of `T` from `base`: memory read as an array is, each element checked against the length. `owner`
	keeps the memory alive: the collector finds a block only from its start, so a span over part of a block (one column of
	several packed together) holds the block's start there, and the span reaches its memory for as long as it lives.
	A span over memory the collector does not own (a native buffer) has a null owner, and whatever holds that memory
	keeps it alive.

	`base`, `length` and `owner` are the first fields, in that order: the runtime reads a span's element in one operation
	by the first two (HashLink's `vspan`). A subclass adds its fields after them. Only the span and its subclasses change
	them, as the constructor sets them: whatever makes a span vouches that `length` elements lie at `base`, inside the
	block `owner` starts. Spans are HashLink's for now; Wasm's linear memory can have them later.
 */
@:only(hl)
class Span<T> {
	/** Where element 0 lies. */
	public var base(default, null):RawPtr<T>;

	/** How many elements lie at `base`. */
	public var length(default, null):Int;

	/** The start of the block `base` lies in, which keeps it alive; null for memory the collector does not own. */
	public var owner(default, null):RawPtr<Dynamic>;

	/**
		A span over the `length` elements at `base`, inside the block `owner` starts (null for memory the collector does
		not own), which the caller vouches for.
	 */
	public function new(base:RawPtr<T>, length:Int, owner:RawPtr<Dynamic>) {
		this.base = base;
		this.length = length;
		this.owner = owner;
	}

	/**
		Element `index`. An index outside `0...length` raises an out-of-bounds error, as an array read does. The compiler
		expands each call into one read, by the element type at the call.
	 */
	public extern function get(index:Int):T;
}
