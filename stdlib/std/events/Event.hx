package std.events;

import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.thread.CancellationToken;

/**
 * Subscribe-only view of a synchronous typed event, exposed by `EventEmitter.event`.
 *
 * Callers attach listeners with `connect` or `connectOnce`, or await the next emission with `next`, and detach
 * subscriptions through the returned `Connection`. Only the owner holding the `EventEmitter<T>` can emit payloads.
 * Pass a `struct` for `T` when an event carries multiple values.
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

	/**
	 * Returns a `Future<T>` that resolves with the next payload emitted by this event.
	 *
	 * If `token` is provided and already cancelled, returns `Future.cancelled()` immediately without attaching a
	 * listener. Cancelling `token`, calling `future.cancel()`, or calling `future.stopObserving()` before the next
	 * emission detaches both the event listener and any token registration.
	 */
	public function next(?token:CancellationToken):Future<T> {
		if (token != null && token.isCancelled())
			return Future.cancelled();
		final promise = new Promise<T>();
		var connection:Null<Connection> = null;
		var tokenRegistration:Null<Disposable> = null;
		function cleanup():Void {
			final currentConnection = connection;
			connection = null;
			if (currentConnection != null)
				currentConnection.disconnect();
			final currentRegistration = tokenRegistration;
			tokenRegistration = null;
			if (currentRegistration != null)
				currentRegistration.dispose();
		}
		connection = emitter.addListener(payload -> {
			cleanup();
			promise.resolve(Success(payload));
		});
		promise.setControls(() -> {
			cleanup();
			promise.cancel();
		}, () -> {
			cleanup();
		});
		if (token != null) {
			final registration = token.onCancel(() -> {
				cleanup();
				promise.cancel();
			});
			if (promise.future.isComplete())
				registration.dispose();
			else
				tokenRegistration = registration;
		}
		return promise.future;
	}

	/** Whether at least one listener is currently connected. */
	public function hasListeners():Bool
		return emitter.hasListeners();

	/** Number of currently connected listeners. */
	public function listenerCount():Int
		return emitter.listenerCount();
}
