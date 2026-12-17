package std.collections;

/**
 * The newest `capacity` values in the order they were pushed: pushing onto a full buffer overwrites the oldest value,
 * in constant time. Index 0 is the oldest value kept, `length - 1` the newest. The slots are allocated once, up front.
 */
class RingBuffer<T> {
	/** How many values the buffer keeps before it overwrites the oldest. */
	public final capacity:Int;

	final ring:Array<Null<T>>;
	// The slot of the oldest value; non-zero only once the buffer has wrapped.
	var head = 0;
	var count = 0;

	/** An empty buffer that keeps up to `capacity` values; a capacity below 1 throws. */
	public function new(capacity:Int) {
		if (capacity <= 0)
			throw new Exception('a ring buffer\'s capacity must be at least 1, not $capacity');
		this.capacity = capacity;
		ring = new Array<Null<T>>(capacity);
	}

	/** How many values are held. */
	public var length(get, never):Int;

	inline function get_length():Int
		return count;

	/** Whether no value is held. */
	public function isEmpty():Bool
		return count == 0;

	/** Whether `capacity` values are held, so the next push overwrites the oldest. */
	public function isFull():Bool
		return count == capacity;

	/** Adds `value` as the newest, overwriting the oldest value when full. */
	public function push(value:T):Void {
		if (count < capacity) {
			ring[slot(count)] = value;
			count++;
			return;
		}
		ring[head] = value;
		head = head + 1 == capacity ? 0 : head + 1;
	}

	/** The value `index` places after the oldest; outside the buffer, throws. */
	public function get(index:Int):T {
		if (index < 0 || index >= count)
			throw new Exception('index $index is outside the ring buffer\'s $count values');
		return cast ring[slot(index)];
	}

	/** The oldest value, or null when empty. */
	public function first():Null<T>
		return count == 0 ? null : ring[head];

	/** The newest value, or null when empty. */
	public function last():Null<T>
		return count == 0 ? null : ring[slot(count - 1)];

	/** Removes every value, releasing the slots that held them. */
	public function clear():Void {
		for (index in 0...count)
			ring[slot(index)] = null;
		head = 0;
		count = 0;
	}

	/** The values from oldest to newest, in a new array. */
	public function toArray():Array<T>
		return [for (index in 0...count) get(index)];

	/** The values from oldest to newest, for `for (value in buffer)`, as they are when iteration starts. */
	public function iterator():Iterator<T>
		return toArray().iterator();

	inline function slot(index:Int):Int {
		var position = head + index;
		return position >= capacity ? position - capacity : position;
	}
}
