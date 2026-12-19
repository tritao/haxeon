package haxeon.audio.spatial;

import haxeon.audio.AudioEvent;
import haxeon.audio.AudioEventSubscription;
import haxeon.audio.AudioEvents;
import haxeon.audio.Voice;
import haxeon.audio.playback.AudioCue;
import haxeon.audio.playback.AudioPlayOptions;
import haxeon.platform.BindingError;
import haxeon.platform.event.EventPump;

import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;

/**
 * Associates an AudioCue with an entity-style spatial transform.
 *
 * The emitter borrows its cue and event pump. Transform setters update every
 * voice currently playing from this emitter; new voices inherit the latest
 * transform when play() is called.
 */
class AudioEmitter implements Disposable {
	final cue:AudioCue;
	final voices:Array<Voice> = [];
	final subscription:AudioEventSubscription;
	var position:Vector3 = Vector3.zero();
	var direction:Vector3 = new Vector3(0.0, 0.0, -1.0);
	var velocity:Vector3 = Vector3.zero();
	var disposed:Bool = false;

	/** An emitter playing `cue` in space; `events` tell it when its voices finish. */
	public function new(cue:AudioCue, events:EventPump) {
		if (cue == null)
			throw BindingError.invalidArgument("AudioEmitter.new", "Audio emitter cue must not be null");
		if (events == null)
			throw BindingError.invalidArgument("AudioEmitter.new", "Audio emitter event pump must not be null");
		this.cue = cue;
		this.subscription = AudioEvents.listen(events, onEvent);
	}

	/** Starts a cue voice with the current transform, or null when the cue is full. */
	public function play(?overrides:AudioPlayOptions):Null<Voice> {
		ensureLive();
		reapDisposedVoices();
		var merged = new AudioPlayOptions();
		if (overrides != null) {
			merged.volume = overrides.volume;
			merged.pitch = overrides.pitch;
			merged.priority = overrides.priority;
		}
		merged.position = overrides != null && overrides.position != null ? overrides.position : position;
		merged.direction = overrides != null && overrides.direction != null ? overrides.direction : direction;
		merged.velocity = overrides != null && overrides.velocity != null ? overrides.velocity : velocity;
		var voice = cue.play(merged);
		if (voice == null)
			return null;
		voices.push(voice);
		return voice;
	}

	/** Updates the world or listener-relative position for all active voices. */
	public function setPosition(value:Vector3):Void {
		ensureLive();
		if (value == null)
			throw BindingError.invalidArgument("AudioEmitter.setPosition", "Audio emitter position must not be null");
		position = value;
		forEachVoice(voice -> voice.setPosition(position));
	}

	/** Updates the forward direction for all active voices. */
	public function setDirection(value:Vector3):Void {
		ensureLive();
		if (value == null)
			throw BindingError.invalidArgument("AudioEmitter.setDirection", "Audio emitter direction must not be null");
		direction = value;
		forEachVoice(voice -> voice.setDirection(direction));
	}

	/** Updates the world velocity for all active voices. */
	public function setVelocity(value:Vector3):Void {
		ensureLive();
		if (value == null)
			throw BindingError.invalidArgument("AudioEmitter.setVelocity", "Audio emitter velocity must not be null");
		velocity = value;
		forEachVoice(voice -> voice.setVelocity(velocity));
	}

	/** Returns the latest emitter position. */
	public function getPosition():Vector3 {
		ensureLive();
		return position;
	}

	/** Returns the latest emitter direction. */
	public function getDirection():Vector3 {
		ensureLive();
		return direction;
	}

	/** Returns the latest emitter velocity. */
	public function getVelocity():Vector3 {
		ensureLive();
		return velocity;
	}

	/** Stops one voice owned by this emitter. */
	public function stop(voice:Voice):Bool {
		ensureLive();
		if (voice == null || !voices.remove(voice))
			return false;
		return cue.stop(voice);
	}

	/** Stops every voice owned by this emitter. */
	public function stopAll():Void {
		ensureLive();
		var failure:Null<Exception> = null;
		var voice = voices.pop();
		while (voice != null) {
			try {
				cue.stop(voice);
			} catch (error:Exception) {
				if (failure == null)
					failure = error;
			}
			voice = voices.pop();
		}
		if (failure != null)
			throw failure;
	}

	/** Returns the number of voices currently owned by this emitter. */
	public function activeVoiceCount():Int {
		ensureLive();
		reapDisposedVoices();
		return voices.length;
	}

	/** Releases the event subscription and stops this emitter's voices. */
	public function dispose():Void {
		if (disposed)
			return;
		subscription.dispose();
		var failure:Null<Exception> = null;
		var voice = voices.pop();
		while (voice != null) {
			try {
				cue.stop(voice);
			} catch (error:Exception) {
				if (failure == null)
					failure = error;
			}
			voice = voices.pop();
		}
		disposed = true;
		if (failure != null)
			throw failure;
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function onEvent(value:AudioEvent):Void {
		switch value {
			case VoiceComplete(source): release(source);
			case VoiceStolen(source): release(source);
			case VoiceLoadFailed(source, _): release(source);
			case VoiceStreamFailed(source, _): release(source);
			case _:
		}
	}

	function release(source:Handle):Void {
		for (index in 0...voices.length) {
			var voice = voices[index];
			if (!voice.isDisposed() && voice.nativeHandle().rawValue == source.rawValue) {
				voices.splice(index, 1);
				return;
			}
		}
	}

	function forEachVoice(action:Voice->Void):Void {
		reapDisposedVoices();
		for (voice in voices)
			action(voice);
	}

	function applyTransform(voice:Voice, overrides:Null<AudioPlayOptions>):Void {
		voice.setPosition(overrides != null && overrides.position != null ? overrides.position : position);
		voice.setDirection(overrides != null && overrides.direction != null ? overrides.direction : direction);
		voice.setVelocity(overrides != null && overrides.velocity != null ? overrides.velocity : velocity);
	}

	function reapDisposedVoices():Void {
		var index = voices.length - 1;
		while (index >= 0) {
			if (voices[index].isDisposed())
				voices.splice(index, 1);
			index--;
		}
	}

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("AudioEmitter.ensureLive", "Audio emitter has been disposed");
	}
}
