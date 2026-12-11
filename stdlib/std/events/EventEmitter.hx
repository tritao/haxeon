package std.events;

import std.events.Connection.Disconnectable;

/**
 * Owner-side emitter for a synchronous typed event.
 *
 * Keep the `EventEmitter<T>` private to the owning object and expose `event` (`Event<T>`) to subscribers so external
 * code can connect listeners without being able to fire the event.
 *
 * Emission is allocation-free and re-entrant safe: disconnecting or connecting listeners during `emit` does not skip
 * other listeners or corrupt iteration.
 */
class EventEmitter<T> {
	/** Subscribe-only view of this emitter. */
	public final event:Event<T>;

	final slots:Array<EventSlot<T>> = [];
	var activeCount = 0;
	var emitting = 0;
	var dirty = false;

	/** Creates a new emitter with no connected listeners. */
	public function new()
		event = new Event<T>(this);

	/**
	 * Synchronously delivers `payload` to every listener connected when `emit` starts, in connection order.
	 *
	 * Listeners disconnected before their turn are skipped; listeners connected during `emit` receive future emissions.
	 */
	public function emit(payload:T):Void {
		var count = slots.length;
		if (count == 0)
			return;
		emitting++;
		defer {
			emitting--;
			if (emitting == 0 && dirty)
				compact();
		}
		for (index in 0...count) {
			var handler = slots[index].handler;
			if (handler != null)
				handler(payload);
		}
	}

	/** Disconnects every currently connected listener. */
	public function clear():Void {
		for (slot in slots)
			slot.handler = null;
		activeCount = 0;
		if (emitting == 0) {
			slots.truncate(0);
			dirty = false;
		} else
			dirty = true;
	}

	/** Whether at least one listener is currently connected. */
	public function hasListeners():Bool
		return activeCount > 0;

	/** Number of currently connected listeners. */
	public function listenerCount():Int
		return activeCount;

	internal function addListener(@:escaping handler:T->Void):Connection {
		var slot = new EventSlot<T>(this, handler);
		slots.push(slot);
		activeCount++;
		return new Connection(slot);
	}

	internal function removeSlot(slot:EventSlot<T>):Void {
		if (slot.handler == null)
			return;
		slot.handler = null;
		activeCount--;
		if (emitting == 0)
			compact();
		else
			dirty = true;
	}

	function compact():Void {
		var write = 0;
		for (read in 0...slots.length) {
			var slot = slots[read];
			if (slot.handler != null) {
				if (write != read)
					slots[write] = slot;
				write++;
			}
		}
		slots.truncate(write);
		dirty = false;
	}
}

internal class EventSlot<T> implements Disconnectable {
	final emitter:EventEmitter<T>;
	public var handler:Null<T->Void>;

	public function new(emitter:EventEmitter<T>, @:escaping handler:T->Void) {
		this.emitter = emitter;
		this.handler = handler;
	}

	public function isActive():Bool
		return handler != null;

	public function detach():Void
		emitter.removeSlot(this);
}
