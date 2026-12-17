package profiler;

/**
	A bounded FIFO: pushing past `capacity` drops the oldest value in O(1). Index 0 is the oldest value kept. A capacity
	of zero keeps nothing.
**/
@:nullSafety(Strict)
class RingBuffer<T> {
	public var capacity(default, null):Int;
	public var length(get, never):Int;

	var items:Array<T> = [];
	// The slot of the oldest value; non-zero only once the buffer has wrapped.
	var head = 0;

	public function new(capacity:Int)
		this.capacity = capacity < 0 ? 0 : capacity;

	inline function get_length():Int
		return items.length;

	public function push(value:T):Void {
		if (capacity == 0)
			return;
		if (items.length < capacity) {
			items.push(value);
			return;
		}
		items[head] = value;
		head = head + 1 == capacity ? 0 : head + 1;
	}

	/** The value `index` places after the oldest; `index` must be in `0...length`. */
	public function get(index:Int):T {
		var slot = head + index;
		return items[slot >= items.length ? slot - items.length : slot];
	}

	public function first():Null<T>
		return items.length == 0 ? null : get(0);

	public function last():Null<T>
		return items.length == 0 ? null : get(items.length - 1);

	public function clear():Void {
		items.truncate(0);
		head = 0;
	}

	/** Changes the capacity, keeping the newest values that fit. */
	public function resize(capacity:Int):Void {
		var kept = toArray(),
			next = capacity < 0 ? 0 : capacity;
		this.capacity = next;
		items = kept.length > next ? kept.slice(kept.length - next) : kept;
		head = 0;
	}

	/** The values from `index` on, oldest first. */
	public function sliceFrom(index:Int):Array<T> {
		var start = index < 0 ? 0 : index;
		return [for (position in start...items.length) get(position)];
	}

	/** The newest values for which `keep` holds, oldest first: the scan walks back from the newest until `keep` fails. */
	public function since(keep:T->Bool):Array<T> {
		var start = items.length;
		while (start > 0 && keep(get(start - 1)))
			start--;
		return sliceFrom(start);
	}

	public function toArray():Array<T>
		return sliceFrom(0);

	public inline function iterator():RingBufferIterator<T>
		return new RingBufferIterator(this);
}

@:nullSafety(Strict)
class RingBufferIterator<T> {
	final buffer:RingBuffer<T>;
	var index = 0;

	public inline function new(buffer:RingBuffer<T>)
		this.buffer = buffer;

	public inline function hasNext():Bool
		return index < buffer.length;

	public inline function next():T
		return buffer.get(index++);
}
