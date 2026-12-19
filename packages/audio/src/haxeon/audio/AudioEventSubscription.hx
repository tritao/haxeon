package haxeon.audio;

import haxeon.platform.event.EventPump;

/** One audio event listener registration on a runtime event pump. */
class AudioEventSubscription implements Disposable {
	final events:EventPump;
	final remove:Void->Void;
	var disposed = false;

	@:allow(haxeon.audio.AudioEvents)
	private function new(events:EventPump, @:escaping remove:Void->Void) {
		this.events = events;
		this.remove = remove;
	}

	/** Stops delivering audio events to this listener. Repeated disposal is safe. */
	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		remove();
	}

	/** Whether this subscription or its event pump has been disposed. */
	public function isDisposed():Bool
		return disposed || events.isDisposed();
}
