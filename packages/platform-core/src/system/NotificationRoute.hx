package haxeon.platform.system;

/** Where the event pump sends what NativeKit reports about one notification: a `Notification` of `haxeon-platform`. */
internal class NotificationRoute {
	/** The id of the request that showed it. */
	public final key:String;

	/** Takes a signal. */
	public final receive:(NotificationSignal) -> Void;

	/** Ends it unshown, when its runtime goes away first. */
	public final abandon:() -> Void;

	/** A route for the notification request `key` showed. */
	public function new(key:String, escaping receive:(NotificationSignal) -> Void, escaping abandon:() -> Void) {
		this.key = key;
		this.receive = receive;
		this.abandon = abandon;
	}
}
