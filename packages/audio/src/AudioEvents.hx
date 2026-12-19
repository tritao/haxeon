package haxeon.audio;

import haxeon.platform.BindingError;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKitTypes.Event;

/** Subscribes to decoded `AudioEvent` notifications routed through a runtime `EventPump`. */
class AudioEvents {
	static final channels:Array<AudioPumpChannel> = [];

	/** Adds an observer which receives decoded audio events polled by `events`. */
	public static function listen(events:EventPump, @:escaping listener:AudioEvent->Void):AudioEventSubscription {
		if (events == null)
			throw BindingError.invalidArgument("AudioEvents.listen", "An event pump is required");
		if (listener == null)
			throw BindingError.invalidArgument("AudioEvents.listen", "Audio event listeners cannot be null");
		var channel = channelFor(events);
		channel.add(listener);
		return new AudioEventSubscription(events, () -> {
			channel.remove(listener);
			if (channel.isEmpty())
				detachChannel(channel);
		});
	}

	static function channelFor(events:EventPump):AudioPumpChannel {
		for (existing in channels)
			if (existing.events == events)
				return existing;
		var channel = new AudioPumpChannel(events, detachChannel);
		channels.push(channel);
		return channel;
	}

	static function detachChannel(channel:AudioPumpChannel):Void {
		channels.remove(channel);
		channel.detach();
	}
}

private class AudioPumpChannel {
	public final events:EventPump;
	final onShutdown:AudioPumpChannel->Void;
	var shutdown:Null<DisposalRegistration> = null;
	var listeners:Array<AudioEvent->Void> = [];
	var detached = false;

	public function new(events:EventPump, @:escaping onShutdown:AudioPumpChannel->Void) {
		this.events = events;
		this.onShutdown = onShutdown;
		events.setAudioHandler(decodeEvent);
		shutdown = events.registerShutdown(handleShutdown);
	}

	public function add(@:escaping listener:AudioEvent->Void):Void
		listeners = listeners.concat([listener]);

	public function remove(listener:AudioEvent->Void):Void {
		var remaining = listeners.copy();
		if (remaining.remove(listener))
			listeners = remaining;
	}

	public function isEmpty():Bool
		return listeners.length == 0;

	public function detach():Void {
		if (detached)
			return;
		detached = true;
		listeners = [];
		if (shutdown != null) {
			shutdown.detach();
			shutdown = null;
		}
		if (!events.isDisposed())
			events.setAudioHandler(null);
	}

	function handleShutdown():Void {
		detached = true;
		listeners = [];
		onShutdown(this);
	}

	function decodeEvent(event:Event):Null<Void->Void> {
		var decoded = AudioEventDecoder.decode(event);
		if (decoded == null)
			return null;
		final value:AudioEvent = decoded;
		return () -> dispatch(value);
	}

	function dispatch(value:AudioEvent):Void {
		var snapshot = listeners;
		var failure:Null<Exception> = null;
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
}
