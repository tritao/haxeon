package haxeon.platform.event;

import haxeon.platform.BindingError;
import haxeon.platform.async.Requests;
import haxeon.platform.interop.DisposalRegistration;
import haxeon.platform.interop.DisposalRegistry;
import haxeon.platform.system.NotificationRoute;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Handle;
import std.async.AsyncLoop;
import std.async.EventDriver;

/**
 * The managed owner of NativeKit's native event queue. It is the event loop of the thread that made it for `std.async`
 * (`AsyncLoop`): timers settle in its `poll`, and `AsyncRuntime.run` polls it while asynchronous work goes on.
 */
class EventPump implements EventDriver {
	/** The asynchronous requests answered through this pump. */
	public final requests:Requests;
	/**
	 * The listeners, and below the routes by source. Subscribing and unsubscribing replace an array rather than change it,
	 * so a dispatch goes through the arrays it started with without copying them.
	 */
	var listeners:Array<(PlatformEvent) -> Void> = [];
	/** What other threads asked to run on the polling one (`post`), under `postedGuard`. */
	final posted:Array<() -> Void> = [];
	final postedGuard = std.thread.Mutex();

	static inline final pointerMovePayloadBytes = 16;
	static inline final maxCoalescedPointerMoves = 256;

	/**
	 * The buffers each poll fills, and the events they hold. Two buffers allow consecutive `PointerMove` events to be
	 * coalesced without decoding discarded moves; both are released before any event is dispatched, so a listener that
	 * polls again finds them empty.
	 */
	var activeBuffer = Event();
	var activeEvent:NativeEvent;
	var lookaheadBuffer = Event();
	var lookaheadEvent:NativeEvent;

	/** A non-matching lookahead event decoded and released while coalescing a preceding `PointerMove`. */
	var deferred:Delivery = Nothing;
	var deferredFlags:Int = 0;

	/** Optional native HTTP event decoder installed by `haxeon-http`. */
	var httpHandler:Null<(Event) -> Null<() -> Void>> = null;
	/** Optional native HTTP server event decoder installed by `haxeon-http`. */
	var httpServerHandler:Null<(Event) -> Null<() -> Void>> = null;
	/** Optional native audio event decoder installed by `haxeon-audio`. */
	var audioHandler:Null<(Event) -> Null<() -> Void>> = null;
	/** Optional native socket, pipe and host name event decoder installed by `haxeon-net`. */
	var ioHandler:Null<(Event) -> Null<() -> Void>> = null;
	/** Cleanups registered by extensions (such as `HttpClient`) that abandon in-flight work on runtime shutdown. */
	final shutdowns = DisposalRegistry();
	/** The notifications showing, by request id. */
	final notifications:Map<String, NotificationRoute> = [];
	final sourceListeners:Map<Int, Array<SourceRoute>> = [];
	/** Its place as the thread's event loop, until it shuts down. */
	final installation:Disposable;
	var disposed:Bool = false;

	@:allow(haxeon.platform.core.Runtime)
	private function new(final externalOwned:Bool = false) {
		requests = Requests();
		activeEvent = NativeEvent(activeBuffer);
		lookaheadEvent = NativeEvent(lookaheadBuffer);
		installation = AsyncLoop.install(this);
	}

	/** The pump that is this thread's event loop: its runtime's, or the one `AsyncRuntime.run` was given. Null without one. */
	public static function current():Null<EventPump>
		return AsyncLoop.current() as? EventPump;

	/**
	 * Creates an event pump for an externally initialized NativeKit runtime (one without a `Runtime` instance polling
	 * its queue, such as an embedded mobile host). Call `shutdownExternal` when the embedder finishes with it.
	 */
	public static function forExternalRuntime():EventPump
		return EventPump(true);

	/**
	 * Polls and releases one native event, then routes its managed snapshot: a request's answer settles its future
	 * (`requests`), anything else reaches the listeners. Consecutive `PointerMove` events for the same source and flags
	 * are coalesced so only the latest position is dispatched. Returns false when the queue was empty.
	 */
	public function poll():Bool {
		ensureLive();
		// Looked at without the lock, which every poll would otherwise take for the rare post. A post that this misses
		// wakes the pump after it: `wait` then sees it under the lock, and the next poll runs it.
		if (posted.length > 0 && runPosted())
			return true;
		switch deferred {
			case Nothing:
			case Happened(PointerMove(source, _, _)):
				var pending = deferred;
				var pendingFlags = deferredFlags;
				deferred = Nothing;
				deferredFlags = 0;
				return deliver(coalesceDeferredPointerMove(pending, source, pendingFlags));
			case _:
				var pending = deferred;
				deferred = Nothing;
				deferredFlags = 0;
				return deliver(pending);
		}
		var polled = NativeKit.nk_poll_event_checked(activeBuffer);
		// An empty queue leaves the event without a kind or a payload: nothing to decode or release.
		if (polled.get_kind() == EventKind.None)
			return false;
		activeEvent.hold();
		if (isCoalescablePointerMove(activeEvent))
			return deliver(coalesceActivePointerMove());
		var handler = NativeEvent.isHttpServerKind(activeEvent.kind) ? httpServerHandler
			: NativeEvent.isIoKind(activeEvent.kind) ? ioHandler : null;
		if (handler != null) {
			// What `deliver` does of a `Handled` or `Nothing`.
			var action = activeEvent.takeHandled(handler);
			if (action == null)
				return false;
			action();
			return true;
		}
		return deliver(activeEvent.take(httpHandler, audioHandler, httpServerHandler, ioHandler));
	}

	static function isCoalescablePointerMove(native:NativeEvent):Bool
		return native.kind == EventKind.PointerMove && native.dataSize == pointerMovePayloadBytes;

	static function isMatchingPointerMove(native:NativeEvent, source:Handle, flags:Int):Bool
		return isCoalescablePointerMove(native) && native.source.rawValue == source.rawValue
			&& native.flags == flags;

	function coalesceDeferredPointerMove(pending:Delivery, source:Handle, flags:Int):Delivery {
		var polled = NativeKit.nk_poll_event_checked(activeBuffer);
		if (polled.get_kind() == EventKind.None)
			return pending;
		activeEvent.hold();
		if (isMatchingPointerMove(activeEvent, source, flags))
			return coalesceActivePointerMove();
		deferredFlags = activeEvent.flags;
		deferred = activeEvent.take(httpHandler, audioHandler, httpServerHandler, ioHandler);
		return pending;
	}

	function coalesceActivePointerMove():Delivery {
		var source = activeEvent.source;
		var flags = activeEvent.flags;
		for (_ in 0...maxCoalescedPointerMoves) {
			var polled:Event;
			try {
				polled = NativeKit.nk_poll_event_checked(lookaheadBuffer);
			} catch (error:Exception) {
				activeEvent.release();
				throw error;
			}
			if (polled.get_kind() == EventKind.None)
				break;
			lookaheadEvent.hold();
			if (isMatchingPointerMove(lookaheadEvent, source, flags)) {
				activeEvent.release();
				swapBuffers();
				continue;
			}
			var latest:Delivery;
			try {
				latest = activeEvent.take(httpHandler, audioHandler, httpServerHandler, ioHandler);
			} catch (error:Exception) {
				lookaheadEvent.release();
				throw error;
			}
			deferredFlags = lookaheadEvent.flags;
			deferred = lookaheadEvent.take(httpHandler, audioHandler, httpServerHandler, ioHandler);
			return latest;
		}
		return activeEvent.take(httpHandler, audioHandler, httpServerHandler, ioHandler);
	}

	function swapBuffers():Void {
		var buffer = activeBuffer;
		activeBuffer = lookaheadBuffer;
		lookaheadBuffer = buffer;
		var native = activeEvent;
		activeEvent = lookaheadEvent;
		lookaheadEvent = native;
	}

	function deliver(delivery:Delivery):Bool {
		return switch delivery {
			case Nothing: false;
			case Happened(value):
				dispatch(value);
				true;
			case Answered(completion):
				requests.complete(completion);
				true;
			case Notified(signal):
				var notification = notifications.get(switch signal {
					case Delivered(id) | Activated(id, _) | Dismissed(id) | Failed(id, _): '$id';
				});
				notification?.receive(signal);
				true;
			case Handled(action):
				action();
				true;
		};
	}

	internal function trackNotification(notification:NotificationRoute):Void
		notifications.set(notification.key, notification);

	internal function forgetNotification(notification:NotificationRoute):Void
		if (notifications.get(notification.key) == notification)
			notifications.remove(notification.key);

	/**
	 * From any thread: runs `action` on the thread that polls, at its next poll, waking a `wait` in progress. A file
	 * watch delivers its changes this way.
	 */
	public function post(escaping action:() -> Void):Void {
		postedGuard.acquire();
		posted.push(action);
		postedGuard.release();
		NativeKit.nk_wake_events();
	}

	/** `post`, as a `Scheduler`. */
	public function schedule(escaping task:() -> Void):Void
		post(task);

	/** `poll`, as an `EventDriver`. */
	public function pumpOnce():Bool
		return poll();

	/** Runs what was posted; whether there was anything. */
	function runPosted():Bool {
		postedGuard.acquire();
		if (posted.length == 0) {
			postedGuard.release();
			return false;
		}
		var actions = posted.splice(0, posted.length);
		postedGuard.release();
		var done = 0;
		try {
			for (action in actions) {
				done++;
				action();
			}
		} catch (error:Exception) {
			// The rest goes on at the next poll, before what was posted since.
			postedGuard.acquire();
			for (index => action in actions.slice(done))
				posted.insert(index, action);
			postedGuard.release();
			throw error;
		}
		return true;
	}

	/** Installs the decoder for native HTTP events before release (used by `haxeon-http`). */
	internal function setHttpHandler(escaping handler:Null<(Event) -> Null<() -> Void>>):Void {
		ensureLive();
		httpHandler = handler;
	}

	/** Installs the decoder for native HTTP server events before release (used by `haxeon-http`). */
	internal function setHttpServerHandler(escaping handler:Null<(Event) -> Null<() -> Void>>):Void {
		ensureLive();
		httpServerHandler = handler;
	}

	/** Installs the decoder for the events of native sockets, pipes and host names before release (used by `haxeon-net`). */
	internal function setIoHandler(escaping handler:Null<(Event) -> Null<() -> Void>>):Void {
		ensureLive();
		ioHandler = handler;
	}

	/** Installs the decoder for native audio events before release (used by `haxeon-audio`). */
	internal function setAudioHandler(escaping handler:Null<(Event) -> Null<() -> Void>>):Void {
		ensureLive();
		audioHandler = handler;
	}

	/** Registers `release` to run when this pump shuts down with its runtime. */
	internal function registerShutdown(escaping release:() -> Void):DisposalRegistration {
		ensureLive();
		return shutdowns.register(release);
	}

	/** Pumps native events and waits until input or the timeout expires; `Math.POSITIVE_INFINITY` waits without a timeout. */
	public function wait(timeoutSeconds:Float):Void {
		ensureLive();
		switch deferred {
			case Nothing:
			case _: return;
		}
		// NativeKit does not see what was posted since the last poll, whose wake is over.
		postedGuard.acquire();
		var ready = posted.length > 0;
		postedGuard.release();
		if (ready)
			return;
		if (timeoutSeconds == Math.POSITIVE_INFINITY)
			NativeKit.nk_wait_events_checked();
		else
			NativeKit.nk_wait_events_timeout_checked(timeoutSeconds);
	}

	/** Adds an observer which receives decoded, fully managed events. */
	public function listen(escaping listener:(PlatformEvent) -> Void):EventSubscription {
		ensureLive();
		if (listener == null)
			throw BindingError.invalidArgument("EventPump.listen", "NativeKit event listeners cannot be null");
		listeners = listeners.concat([listener]);
		return EventSubscription(this, () -> {
			var remaining = listeners.copy();
			if (remaining.remove(listener)) listeners = remaining;
		});
	}

	/**
	 * Routes key, window close and resize, surface ready, lost, and resize, and frame completion events by source.
	 * Returning true from a key handler stops subsequent handlers for that source.
	 */
	public function listenSource(source:Handle, escaping listener:(PlatformEvent) -> Bool):EventSubscription {
		ensureLive();
		if (!source.isValid() || listener == null)
			throw BindingError.invalidArgument("EventPump.listenSource", "A live source and listener are required");
		var id = source.rawValue;
		var route = SourceRoute(listener);
		var known = sourceListeners.get(id);
		sourceListeners.set(id, known == null ? [route] : known.concat([route]));
		return EventSubscription(this, () -> {
			route.active = false;
			var current = sourceListeners.get(id);
			if (current == null) return;
			var remaining = current.copy();
			if (!remaining.remove(route)) return;
			if (remaining.length == 0)
				sourceListeners.remove(id);
			else
				sourceListeners.set(id, remaining);
		});
	}

	/** Reports whether this runtime's event pump has been shut down. */
	public function isDisposed():Bool
		return disposed;

	/** Shuts down an event pump created with `forExternalRuntime()`. Repeated calls are safe. */
	public function shutdownExternal():Void {
		if (!externalOwned) {
			throw BindingError.invalidState("EventPump.shutdownExternal",
				"Only an event pump created with EventPump.forExternalRuntime can be shut down externally");
		}
		if (disposed)
			return;
		runtimeShutdown();
	}

	/** Stops the pump after its owning runtime shuts down. */
	@:allow(haxeon.platform.core.Runtime)
	private function runtimeShutdown():Void {
		disposed = true;
		installation.dispose();
		deferred = Nothing;
		deferredFlags = 0;
		httpHandler = null;
		httpServerHandler = null;
		audioHandler = null;
		ioHandler = null;
		listeners = [];
		sourceListeners.clear();
		shutdowns.releaseAll();
		for (notification in [for (notification in notifications) notification])
			notification.abandon();
		notifications.clear();
		requests.runtimeShutdown();
	}

	/** Routes a decoded value through the same request and listener path as poll(). */
	public function dispatch(value:PlatformEvent):Void {
		ensureLive();
		if (value == null)
			return;
		var snapshot = listeners;
		var failure:Null<Exception> = null;
		try {
			requests.handle(value);
		} catch (error:Exception) {
			failure = error;
		}
		var source = switch value {
			case Key(source, _, _, _, _) | WindowClose(source) | WindowResize(source, _,
				_) | SurfaceReady(source) | SurfaceLost(source)
				| SurfaceResize(source, _, _, _, _) | SurfaceFrameComplete(source, _, _): source;
			case _: null;
		};
		var keyEvent = switch value {
			case Key(_, _, _, _, _): true;
			case _: false;
		};
		if (source != null) {
			var routes = sourceListeners.get(source.rawValue);
			if (routes != null) {
				for (route in routes) {
					if (!route.active || disposed)
						continue;
					try {
						if (route.listener(value) && keyEvent)
							break;
					} catch (error:Exception) {
						if (failure == null)
							failure = error;
					}
				}
			}
		}
		for (listener in snapshot) {
			try {
				listener(value);
			} catch (error:Exception) {
				if (failure == null)
					failure = error;
			}
		}
		if (failure != null)
			throw failure;
	}

	function ensureLive():Void {
		if (disposed) {
			throw BindingError.disposed("EventPump.ensureLive",
				"NativeKit event pump has been disposed with its runtime");
		}
	}
}

private class SourceRoute {
	public final listener:(PlatformEvent) -> Bool;
	public var active = true;

	public function new(escaping listener:(PlatformEvent) -> Bool) this.listener = listener;
}
