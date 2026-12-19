package std.async;

import std.collections.Deque;

/**
 * Single-threaded asynchronous FIFO queue with optional bounded backpressure. Works identically on every
 * target without OS threads: senders and receivers suspend via `Future` and resume inline when their
 * counterpart arrives or the channel closes.
 */
class AsyncChannel<T> {
	final buffer = new Deque<T>();
	final receivers = new Deque<Promise<Null<T>>>();
	final senders = new Deque<PendingSend<T>>();
	final capacity:Int;
	var closed = false;

	/**
	 * An async channel holding up to `capacity` buffered values (`capacity > 0`), or unbounded when
	 * `capacity <= 0`.
	 */
	public function new(capacity:Int = 0) {
		this.capacity = capacity <= 0 ? 0 : capacity;
	}

	/**
	 * Sends `value`: delivers directly to a waiting receiver if present, buffers if space is available,
	 * or suspends until a receiver makes room. Settles as `Cancelled` if the channel is closed before
	 * delivery.
	 */
	public function send(value:T):Future<Void> {
		final promise = new Promise<Void>();
		if (closed) {
			promise.cancel();
			return promise.future;
		}
		final receiver = nextReceiver();
		if (receiver != null) {
			receiver.complete(value);
			promise.complete();
			return promise.future;
		}
		if (capacity == 0 || buffer.length < capacity) {
			buffer.pushBack(value);
			promise.complete();
			return promise.future;
		}
		senders.pushBack(new PendingSend<T>(value, promise));
		return promise.future;
	}

	/**
	 * Sends `value` without suspending: delivers to a waiting receiver or buffers if space is available.
	 * Returns `false` when the channel is closed or full.
	 */
	public function trySend(value:T):Bool {
		if (closed)
			return false;
		final receiver = nextReceiver();
		if (receiver != null) {
			receiver.complete(value);
			return true;
		}
		if (capacity > 0 && buffer.length >= capacity)
			return false;
		buffer.pushBack(value);
		return true;
	}

	/**
	 * Receives the next value in FIFO order, suspending until one is sent. Settles with `null` once
	 * the channel is closed and every buffered value has been drained.
	 */
	public function receive():Future<Null<T>> {
		final promise = new Promise<Null<T>>();
		if (!buffer.isEmpty()) {
			final value = buffer.popFront();
			promoteSender();
			promise.complete(value);
			return promise.future;
		}
		if (closed) {
			promise.complete(null);
			return promise.future;
		}
		receivers.pushBack(promise);
		return promise.future;
	}

	/**
	 * Receives the next buffered value without suspending, or `null` when no value is currently buffered.
	 */
	public function tryReceive():Null<T> {
		if (buffer.isEmpty())
			return null;
		final value = buffer.popFront();
		promoteSender();
		return value;
	}

	/**
	 * Closes the channel: buffered values can still be received, waiting receivers settle with `null`,
	 * and waiting or subsequent senders settle as `Cancelled`.
	 */
	public function close():Void {
		if (closed)
			return;
		closed = true;
		final pendingReceivers:Array<Promise<Null<T>>> = [];
		while (!receivers.isEmpty()) {
			final receiver = receivers.popFront();
			if (receiver != null && !receiver.future.isComplete())
				pendingReceivers.push(receiver);
		}
		final pendingSenders:Array<Promise<Void>> = [];
		while (!senders.isEmpty()) {
			final sender = senders.popFront();
			if (sender != null && !sender.promise.future.isComplete())
				pendingSenders.push(sender.promise);
		}
		for (receiver in pendingReceivers)
			receiver.complete(null);
		for (sender in pendingSenders)
			sender.cancel();
	}

	/** Whether `close` has been called. */
	public function isClosed():Bool
		return closed;

	/** How many values are currently buffered waiting to be received. */
	public function length():Int
		return buffer.length;

	function nextReceiver():Null<Promise<Null<T>>> {
		while (!receivers.isEmpty()) {
			final pending = receivers.popFront();
			if (pending != null && !pending.future.isComplete())
				return pending;
		}
		return null;
	}

	function promoteSender():Void {
		if (closed)
			return;
		while (!senders.isEmpty()) {
			final pending = senders.popFront();
			if (pending == null || pending.promise.future.isComplete())
				continue;
			buffer.pushBack(pending.value);
			pending.promise.complete();
			return;
		}
	}
}

private class PendingSend<T> {
	public final value:T;
	public final promise:Promise<Void>;

	public function new(value:T, promise:Promise<Void>) {
		this.value = value;
		this.promise = promise;
	}
}
