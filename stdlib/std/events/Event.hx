package std.events;

/**
 * Subscribe-only view of a synchronous typed event, exposed by `EventEmitter.event`.
 *
 * Callers attach listeners with `connect` or `connectOnce` and detach them through the returned `Connection`. Only the
 * owner holding the `EventEmitter<T>` can emit payloads. Pass a `struct` for `T` when an event carries multiple values.
 */
class Event<T> {
	final emitter:EventEmitter<T>;

	internal function new(emitter:EventEmitter<T>)
		this.emitter = emitter;

	/**
	 * Registers `handler` to be invoked synchronously on each subsequent `EventEmitter.emit`.
	 *
	 * Listeners connected while an emission is already in progress begin receiving on the next emission.
	 */
	public function connect(@:escaping handler:T->Void):Connection {
		if (handler == null)
			throw new Exception("event handler must not be null");
		return emitter.addListener(handler);
	}

	/**
	 * Registers `handler` to be invoked at most once, disconnecting automatically before `handler` runs.
	 */
	public function connectOnce(@:escaping handler:T->Void):Connection {
		if (handler == null)
			throw new Exception("event handler must not be null");
		var connection:Null<Connection> = null;
		connection = emitter.addListener(payload -> {
			var connected = connection;
			if (connected != null)
				connected.disconnect();
			handler(payload);
		});
		return connection;
	}

	/** Whether at least one listener is currently connected. */
	public function hasListeners():Bool
		return emitter.hasListeners();

	/** Number of currently connected listeners. */
	public function listenerCount():Int
		return emitter.listenerCount();
}
