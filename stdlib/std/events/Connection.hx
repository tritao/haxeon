package std.events;

/** Internal handle backed by an event slot, detached on `Connection.disconnect`. */
internal interface Disconnectable {
	function isActive():Bool;
	function detach():Void;
}

/**
 * Handle to a listener registered with `Event.connect` or `Event.connectOnce`.
 *
 * Call `disconnect()` (or `dispose()`) to stop receiving future payloads. Disconnecting removes only this specific
 * registration, never by comparing closures for equality, and is idempotent.
 */
class Connection implements Disposable {
	var handle:Null<Disconnectable>;

	internal function new(handle:Disconnectable)
		this.handle = handle;

	/** Whether this connection is still attached to its event. */
	public function isConnected():Bool {
		var current = handle;
		return current != null && current.isActive();
	}

	/** Detaches the listener from its event; subsequent calls do nothing. */
	public function disconnect():Void {
		var current = handle;
		if (current == null)
			return;
		handle = null;
		current.detach();
	}

	/** Alias for `disconnect`, for `Disposable` cleanup (`use` / `defer`). */
	public function dispose():Void
		disconnect();
}
