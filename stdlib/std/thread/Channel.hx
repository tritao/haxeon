package std.thread;

import std.collections.Deque;
import std.time.Instant;

/**
 * Values passed between threads in the order they are sent. A bounded channel (`new Channel(capacity)`) makes a sender
 * wait while it is full; an unbounded one (`new Channel()`) never does. `close` ends it: what was sent before is still
 * received, then `receive` answers `Closed`.
 */
@:threadSafe
class Channel<T> {
	final queue = new Deque<T>();
	final condition = new Condition();
	final capacity:Int;
	var closed = false;

	/** A channel holding up to `capacity` values waiting to be received, or any number without one (0). */
	public function new(capacity:Int = 0) {
		if (capacity < 0)
			throw new Exception('the channel capacity $capacity is negative');
		this.capacity = capacity;
	}

	/** Sends `value`, waiting while a bounded channel is full. `Closed` when the channel is closed. */
	public function send(value:T):Result<Void, ChannelError> {
		condition.acquire();
		while (!closed && full())
			condition.wait();
		if (closed) {
			condition.release();
			return Err(Closed);
		}
		queue.pushBack(value);
		condition.broadcast();
		condition.release();
		return Ok();
	}

	/** Sends `value` without waiting: `Full` when a bounded channel is full, `Closed` when it is closed. */
	public function trySend(value:T):Result<Void, ChannelError> {
		condition.acquire();
		var answer:Result<Void, ChannelError> = if (closed) Err(Closed) else if (full()) Err(Full) else {
			queue.pushBack(value);
			condition.broadcast();
			Ok();
		};
		condition.release();
		return answer;
	}

	/**
	 * The next value, waiting for one to be sent: up to `timeoutSeconds` (`TimedOut` past it), or without limit when it is
	 * negative. `Closed` when the channel is closed and every value sent has been received.
	 */
	public function receive(timeoutSeconds:Float = -1):Result<T, ChannelError> {
		var deadline = timeoutSeconds < 0 ? null : Instant.now().after(timeoutSeconds);
		condition.acquire();
		while (queue.isEmpty() && !closed) {
			if (deadline == null) {
				condition.wait();
				continue;
			}
			// A wait can end early or spuriously: the time left is taken again each time round.
			var left = deadline.secondsSince(Instant.now());
			if (left <= 0) {
				condition.release();
				return Err(TimedOut);
			}
			condition.wait(left);
		}
		var answer:Result<T, ChannelError> = queue.isEmpty() ? Err(Closed) : Ok(cast queue.popFront());
		condition.broadcast();
		condition.release();
		return answer;
	}

	/** The next value without waiting: `Empty` when none is waiting, `Closed` when the channel is closed and drained. */
	public function tryReceive():Result<T, ChannelError> {
		condition.acquire();
		var answer:Result<T, ChannelError> = if (!queue.isEmpty()) Ok(cast queue.popFront()) else if (closed)
			Err(Closed)
			else Err(Empty);
		if (answer.isOk())
			condition.broadcast();
		condition.release();
		return answer;
	}

	/** Closes the channel, waking every waiting thread: no more is sent, and what was sent can still be received. */
	public function close():Void {
		condition.acquire();
		closed = true;
		condition.broadcast();
		condition.release();
	}

	/** How many values wait to be received. */
	public function length():Int {
		condition.acquire();
		var count = queue.length;
		condition.release();
		return count;
	}

	inline function full():Bool
		return capacity > 0 && queue.length >= capacity;
}
