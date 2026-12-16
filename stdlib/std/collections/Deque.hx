package std.collections;

/**
 * A sequence that adds and removes at both ends in constant time: a queue (`pushBack`, `popFront`), a stack
 * (`pushBack`, `popBack`), or both. Values are kept in a ring that doubles when full.
 */
class Deque<T> {
	var ring:Array<Null<T>> = [null, null, null, null, null, null, null, null];
	var head = 0;
	var count = 0;

	/** An empty deque. */
	public function new() {}

	/** How many values are held. */
	public var length(get, never):Int;

	inline function get_length():Int
		return count;

	/** Whether no value is held. */
	public function isEmpty():Bool
		return count == 0;

	/** Adds `value` at the back. */
	public function pushBack(value:T):Void {
		if (count == ring.length)
			grow();
		ring[(head + count) & (ring.length - 1)] = value;
		count++;
	}

	/** Adds `value` at the front. */
	public function pushFront(value:T):Void {
		if (count == ring.length)
			grow();
		head = (head - 1) & (ring.length - 1);
		ring[head] = value;
		count++;
	}

	/** Removes and answers the front value, or null when empty. */
	public function popFront():Null<T> {
		if (count == 0)
			return null;
		var value = ring[head];
		ring[head] = null;
		head = (head + 1) & (ring.length - 1);
		count--;
		return value;
	}

	/** Removes and answers the back value, or null when empty. */
	public function popBack():Null<T> {
		if (count == 0)
			return null;
		var slot = (head + count - 1) & (ring.length - 1);
		var value = ring[slot];
		ring[slot] = null;
		count--;
		return value;
	}

	/** The front value, or null when empty. */
	public function first():Null<T>
		return count == 0 ? null : ring[head];

	/** The back value, or null when empty. */
	public function last():Null<T>
		return count == 0 ? null : ring[(head + count - 1) & (ring.length - 1)];

	/** The value `index` places from the front; outside the deque, throws. */
	public function get(index:Int):T {
		if (index < 0 || index >= count)
			throw new Exception('index $index is outside the deque\'s $count values');
		return cast ring[(head + index) & (ring.length - 1)];
	}

	/** Removes every value. */
	public function clear():Void {
		var mask = ring.length - 1;
		for (index in 0...count)
			ring[(head + index) & mask] = null;
		head = 0;
		count = 0;
	}

	/** The values from front to back, for `for (value in deque)`, as they are when iteration starts. */
	public function iterator():Iterator<T>
		return [for (index in 0...count) get(index)].iterator();

	function grow():Void {
		var mask = ring.length - 1;
		var larger = new Array<Null<T>>(ring.length * 2);
		for (index in 0...count)
			larger[index] = ring[(head + index) & mask];
		ring = larger;
		head = 0;
	}
}
