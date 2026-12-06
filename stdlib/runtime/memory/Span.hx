package runtime.memory;

/**
	`length` elements of `T` from `base`: memory read as an array is, each element checked against the length, but
	which the span does not own. Whatever holds the memory keeps it alive; a span over memory the collector owns must be
	held beside the start of that memory.

	`base` and `length` are the first fields, in that order: the runtime reads a span's element in one operation by them
	(HashLink's `vspan`). A subclass adds its fields after them. Only the span and its subclasses change them, as the
	constructor sets them: whatever makes a span vouches that `length` elements lie at `base`. Spans are HashLink's for now;
	Wasm's linear memory can have them later.
 */
@:only(hl)
class Span<T> {
	/** Where element 0 lies. */
	public var base(default, null):RawPtr<T>;

	/** How many elements lie at `base`. */
	public var length(default, null):Int;

	/** A span over the `length` elements at `base`, which the caller vouches for. */
	public function new(base:RawPtr<T>, length:Int) {
		this.base = base;
		this.length = length;
	}

	/**
		Element `index`. An index outside `0...length` raises an out-of-bounds error, as an array read does. The compiler
		expands each call into one read, by the element type at the call.
	 */
	public extern function get(index:Int):T;
}
