package haxeon.platform.system;

import haxeon.platform.event.EventPump;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitWindow;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;

/**
	A desktop notification the app showed. `shown` settles once the platform shows it, or with why it could not. The
	user may then activate it, with the action they chose (`onActivated`), or dismiss it (`onDismissed`); either ends
	it, as does `close`, which removes it from the screen.
 **/
class Notification {
	/** Whether the platform showed it. */
	public final shown:Future<Result<Void, NativeKitError>>;

	final shownPromise = Promise<Result<Void, NativeKitError>>();
	var activated:Null<(String) -> Void> = null;
	var dismissed:Null<() -> Void> = null;
	var ended = false;
	var route:Null<NotificationRoute> = null;

	function new(final events:EventPump, final request:Int64) {
		shown = shownPromise.future;
	}

	/** Shows a notification of `options`, answering through `events`; `Unsupported` where the platform has none. */
	public static function show(events:EventPump, options:NotificationOptions):Result<Notification, NativeKitError> {
		if (events == null || options == null || options.title == null || options.title.length == 0)
			throw BindingError.invalidArgument("Notification.show", "A notification needs an event pump and a title");
		var started = NativeKitWindow.nk_notification_show(options.nativeValue());
		return NativeKitStatus.made(started.status, "Notification.show", NativeKit.nk_last_error(), () -> {
			var notification = Notification(events, started.out_request);
			notification.listen();
			notification;
		});
	}

	/** Calls `handler` with the action the user chose when they activate the notification ("default" for its body). */
	public function onActivated(escaping handler:(String) -> Void):Void
		activated = handler;

	/** Calls `handler` when the notification is dismissed, by the user, the platform or `close`. */
	public function onDismissed(escaping handler:() -> Void):Void
		dismissed = handler;

	/** Removes the notification; `onDismissed` follows. Does nothing once it has ended. */
	public function close():Void {
		if (ended)
			return;
		NativeKitStatus.check(NativeKitWindow.nk_notification_close(request), "Notification.close",
			NativeKit.nk_last_error());
	}

	/** Whether it has ended: activated, dismissed, or failed to show. */
	public function isEnded():Bool
		return ended;

	/** Has the pump hand this its signals, until it ends. */
	function listen():Void {
		var listening = NotificationRoute('$request', receive, abandon);
		route = listening;
		events.trackNotification(listening);
	}

	function receive(signal:NotificationSignal):Void
		switch signal {
			case Delivered(_):
				settle(Ok());
			case Activated(_, action):
				settle(Ok());
				end();
				if (activated != null)
					activated(action);
			case Dismissed(_):
				settle(Ok());
				end();
				if (dismissed != null)
					dismissed();
			case Failed(_, error):
				settle(Err(error));
				end();
		}

	/** Ends it unshown, when its runtime goes away first. */
	function abandon():Void {
		if (!shown.isComplete())
			shownPromise.resolve(Outcome.Cancelled);
		ended = true;
	}

	function settle(answer:Result<Void, NativeKitError>):Void
		if (!shown.isComplete())
			shownPromise.resolve(Success(answer));

	function end():Void {
		ended = true;
		if (route != null)
			events.forgetNotification(route);
	}
}
