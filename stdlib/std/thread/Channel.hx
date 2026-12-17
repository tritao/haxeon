package std.thread;

import std.collections.Deque;
import std.time.Duration;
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
		defer condition.release();
		while (!closed && full())
			condition.wait();
		if (closed)
			return Err(Closed);
		queue.pushBack(value);
		if (capacity == 0)
			condition.signal();
		else
			condition.broadcast();
		return Ok();
	}

	/** Sends `value` without waiting: `Full` when a bounded channel is full, `Closed` when it is closed. */
	public function trySend(value:T):Result<Void, ChannelError> {
		condition.acquire();
		defer condition.release();
		if (closed)
			return Err(Closed);
		if (full())
			return Err(Full);
		queue.pushBack(value);
		if (capacity == 0)
			condition.signal();
		else
			condition.broadcast();
		return Ok();
	}

	/**
	 * The next value, waiting for one to be sent: up to `timeoutSeconds` (`TimedOut` past it), or without limit when it is
	 * negative. `Closed` when the channel is closed and every value sent has been received. Throws when `timeoutSeconds`
	 * is NaN.
	 */
	public function receive(timeoutSeconds:Float = -1):Result<T, ChannelError>
		return receiveWithin(Duration.fromTimeoutSeconds(timeoutSeconds));

	/**
	 * The next value, waiting for one to be sent: up to `timeout` (`TimedOut` past it), or without limit when it is
	 * `Duration.forever()`. `Closed` when the channel is closed and every value sent has been received.
	 */
	public function receiveWithin(timeout:Duration):Result<T, ChannelError> {
		if (timeout.isZero())
			return switch tryReceive() {
				case Err(Empty): Err(TimedOut);
				case other: other;
			};
		var deadline = timeout.isForever() ? null : Instant.now().afterDuration(timeout);
		condition.acquire();
		defer condition.release();
		while (queue.isEmpty() && !closed) {
			if (deadline == null) {
				condition.wait();
				continue;
			}
			// A wait can end early or spuriously: the time left is taken again each time round.
			var left = deadline.secondsSince(Instant.now());
			if (!(left > 0))
				return Err(TimedOut);
			condition.wait(left);
		}
		var answer:Result<T, ChannelError> = queue.isEmpty() ? Err(Closed) : Ok(cast queue.popFront());
		if (capacity > 0 && answer.isOk())
			condition.broadcast();
		return answer;
	}

	/** The next value without waiting: `Empty` when none is waiting, `Closed` when the channel is closed and drained. */
	public function tryReceive():Result<T, ChannelError> {
		condition.acquire();
		defer condition.release();
		var answer:Result<T, ChannelError> = if (!queue.isEmpty()) Ok(cast queue.popFront()) else if (closed)
			Err(Closed)
			else Err(Empty);
		if (capacity > 0 && answer.isOk())
			condition.broadcast();
		return answer;
	}

	/** Closes the channel, waking every waiting thread: no more is sent, and what was sent can still be received. */
	public function close():Void {
		condition.acquire();
		defer condition.release();
		closed = true;
		condition.broadcast();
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
