package haxeon.platform.event;

import haxeon.platform.BindingError;
import haxeon.platform.Notification;
import haxeon.platform.Runtime;
import haxeon.platform.async.Requests;
import haxeon.platform.http.HttpExchange;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Handle;

/** The managed owner of NativeKit's native event queue. */
class EventPump {
	/** The asynchronous requests answered through this pump. */
	public final requests:Requests;
	/**
	 * The listeners, and below the routes by source. Subscribing and unsubscribing replace an array rather than change it,
	 * so a dispatch goes through the arrays it started with without copying them.
	 */
	var listeners:Array<PlatformEvent->Void> = [];
	/** What other threads asked to run on the polling one (`post`), under `postedGuard`. */
	final posted:Array<Void->Void> = [];
	final postedGuard = new std.thread.Mutex();

	/**
	 * The buffer each poll fills, and the event it holds. A poll releases it, which clears it, before its event is
	 * dispatched, so a listener that polls again finds it empty.
	 */
	final event = new Event();

	/** The polled event the buffer holds, read through one object for every poll. */
	final current:NativeEvent;

	/** The HTTP requests in flight, by request id. */
	final exchanges:Map<String, HttpExchange> = [];
	/** The notifications showing, by request id. */
	final notifications:Map<String, Notification> = [];
	final sourceListeners:Map<Int, Array<SourceRoute>> = [];
	final externalOwned:Bool;
	var disposed:Bool = false;

	@:allow(haxeon.platform.Runtime)
	private function new(externalOwned:Bool = false) {
		this.externalOwned = externalOwned;
		requests = new Requests();
		current = new NativeEvent(event);
	}

	/**
	 * Creates an event pump for an externally initialized NativeKit runtime (one without a `Runtime` instance polling
	 * its queue, such as an embedded mobile host). Call `shutdownExternal` when the embedder finishes with it.
	 */
	public static function forExternalRuntime():EventPump
		return new EventPump(true);

	/**
	 * Polls and releases one native event, then routes its managed snapshot: a request's answer settles its future
	 * (`requests`), anything else reaches the listeners. Returns false when the queue was empty.
	 */
	public function poll():Bool {
		ensureLive();
		if (runPosted())
			return true;
		var polled = NativeKit.nk_poll_event_checked(event);
		// An empty queue leaves the event without a kind or a payload: nothing to decode or release.
		if (polled.get_kind() == EventKind.None)
			return false;
		current.hold();
		return switch current.take() {
			case Nothing: false;
			case Happened(value):
				dispatch(value);
				true;
			case Answered(completion):
				requests.complete(completion);
				true;
			case Exchanged(signal):
				var exchange = exchanges.get(switch signal {
					case Headers(id, _) | DataAvailable(id) | Progress(id, _) | Complete(id, _): '$id';
				});
				if (exchange != null)
					exchange.receive(signal);
				true;
			case Notified(signal):
				var notification = notifications.get(switch signal {
					case Delivered(id) | Activated(id, _) | Dismissed(id) | Failed(id, _): '$id';
				});
				if (notification != null)
					notification.receive(signal);
				true;
		};
	}

	@:allow(haxeon.platform.Notification)
	internal function trackNotification(notification:Notification):Void
		notifications.set(notification.key(), notification);

	@:allow(haxeon.platform.Notification)
	internal function forgetNotification(notification:Notification):Void
		if (notifications.get(notification.key()) == notification)
			notifications.remove(notification.key());

	/**
	 * From any thread: runs `action` on the thread that polls, at its next poll, waking a `wait` in progress. A file
	 * watch delivers its changes this way.
	 */
	internal function post(@:escaping action:Void->Void):Void {
		postedGuard.acquire();
		posted.push(action);
		postedGuard.release();
		NativeKit.nk_wake_events();
	}

	/** Runs what was posted; whether there was anything. */
	function runPosted():Bool {
		postedGuard.acquire();
		if (posted.length == 0) {
			postedGuard.release();
			return false;
		}
		var actions = posted.splice(0, posted.length);
		postedGuard.release();
		for (action in actions)
			action();
		return actions.length > 0;
	}

	@:allow(haxeon.platform.http.HttpClient)
	internal function trackExchange(exchange:HttpExchange):Void
		exchanges.set(exchange.key(), exchange);

	@:allow(haxeon.platform.http.HttpClient)
	internal function forgetExchange(exchange:HttpExchange):Void
		if (exchanges.get(exchange.key()) == exchange)
			exchanges.remove(exchange.key());

	/** Pumps native events and waits until input or the timeout expires; `Math.POSITIVE_INFINITY` waits without a timeout. */
	public function wait(timeoutSeconds:Float):Void {
		ensureLive();
		if (timeoutSeconds == Math.POSITIVE_INFINITY)
			NativeKit.nk_wait_events_checked();
		else
			NativeKit.nk_wait_events_timeout_checked(timeoutSeconds);
	}

	/** Adds an observer which receives decoded, fully managed events. */
	public function listen(@:escaping listener:PlatformEvent->Void):EventSubscription {
		ensureLive();
		if (listener == null)
			throw BindingError.invalidArgument("EventPump.listen", "NativeKit event listeners cannot be null");
		listeners = listeners.concat([listener]);
		return new EventSubscription(this, () -> {
			var remaining = listeners.copy();
			if (remaining.remove(listener)) listeners = remaining;
		});
	}

	/**
	 * Routes key, window close and resize, surface ready, lost, and resize, and frame completion events by source.
	 * Returning true from a key handler stops subsequent handlers for that source.
	 */
	public function listenSource(source:Handle, @:escaping listener:PlatformEvent->Bool):EventSubscription {
		ensureLive();
		if (!source.isValid() || listener == null)
			throw BindingError.invalidArgument("EventPump.listenSource", "A live source and listener are required");
		var id = source.rawValue;
		var route = new SourceRoute(listener);
		var known = sourceListeners.get(id);
		sourceListeners.set(id, known == null ? [route] : known.concat([route]));
		return new EventSubscription(this, () -> {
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
		if (!externalOwned)
			throw BindingError.invalidState("EventPump.shutdownExternal",
				"Only an event pump created with EventPump.forExternalRuntime can be shut down externally");
		if (disposed)
			return;
		runtimeShutdown();
	}

	/** Stops the pump after its owning runtime shuts down. */
	@:allow(haxeon.platform.Runtime)
	private function runtimeShutdown():Void {
		disposed = true;
		listeners = [];
		sourceListeners.clear();
		for (exchange in [for (exchange in exchanges) exchange])
			exchange.abandon();
		exchanges.clear();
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
		var failure:Dynamic = null;
		try {
			requests.handle(value);
		} catch (error:Dynamic) {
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
					} catch (error:Dynamic) {
						if (failure == null)
							failure = error;
					}
				}
			}
		}
		for (listener in snapshot) {
			try {
				listener(value);
			} catch (error:Dynamic) {
				if (failure == null)
					failure = error;
			}
		}
		if (failure != null)
			throw failure;
	}

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("EventPump.ensureLive",
				"NativeKit event pump has been disposed with its runtime");
	}
}


private class SourceRoute {
	public final listener:PlatformEvent->Bool;
	public var active = true;

	public function new(@:escaping listener:PlatformEvent->Bool) this.listener = listener;
}
