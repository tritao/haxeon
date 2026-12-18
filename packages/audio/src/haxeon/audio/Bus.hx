package haxeon.audio;

import haxeon.platform.BindingError;

import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;
import nativekit.ffi.NativeKitTypes;

/** A mixer bus that groups sounds under shared volume and transport controls. */
class Bus implements Disposable {
	/** Passed as fade's starting volume to use the current fader volume. */
	public static inline var CURRENT_VOLUME:Float = -1.0;

	final value:BusHandle;
	final owned:OwnedBusHandle;
	final effects:Array<BusEffect> = [];
	final sends:Array<BusSend> = [];
	var disposed:Bool = false;

	private function new(owned:OwnedBusHandle) {
		this.owned = owned;
		this.value = owned.borrow();
	}

	/** A bus feeding `parent`, or the master output. */
	public static function create(?parent:Bus):Bus {
		var options = new NativeBusOptions();
		options.struct_size = NativeBusOptions.byteSize();
		var parentHandle = BusHandle.invalid();
		if (parent != null)
			parentHandle = parent.nativeHandle();
		options.parent = parentHandle;
		var made = NativeKitAudio.nk_audio_bus_create(options);
		AudioResult.check(made.status, "audio.bus.create");
		return new Bus(made.out_bus);
	}

	internal function nativeHandle():BusHandle {
		ensureLive();
		return value;
	}

	/** Lets the voices routed through it play. */
	public function start():Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_start(value), "audio.bus.start");
	}

	/** Silences the voices routed through it until `start`. */
	public function stop():Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_stop(value), "audio.bus.stop");
	}

	/** Routes this bus through a parent bus, or directly to the master endpoint. */
	public function setParent(parent:Null<Bus>):Void {
		ensureLive();
		var parentHandle = BusHandle.invalid();
		if (parent != null)
			parentHandle = parent.nativeHandle();
		AudioResult.check(NativeKitAudio.nk_audio_bus_set_parent(value, parentHandle),
			"audio.bus.setParent");
	}

	/** Returns whether this bus is routed through a live parent bus handle. */
	public function hasParent():Bool {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_get_parent(value);
		AudioResult.check(result.status, "audio.bus.hasParent");
		return result.out_parent.rawValue != 0;
	}

	/** Schedules the bus to start at an absolute process-wide audio time in PCM frames. */
	public function scheduleStart(timeFrames:Int64):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_schedule_start(value, timeFrames),
			"audio.bus.scheduleStart");
	}

	/** Schedules the bus to stop at an absolute process-wide audio time in PCM frames. */
	public function scheduleStop(timeFrames:Int64):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_schedule_stop(value, timeFrames),
			"audio.bus.scheduleStop");
	}

	/** Clears scheduled start, stop, and fade transitions. */
	public function clearSchedule():Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_clear_schedule(value),
			"audio.bus.clearSchedule");
	}

	/** Whether it is started. */
	public function isPlaying():Bool {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_is_playing(value);
		AudioResult.check(result.status, "audio.bus.isPlaying");
		return result.out_playing;
	}

	/** Sets its linear gain. */
	public function setVolume(volume:Float):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_set_volume(value, volume),
			"audio.bus.setVolume");
	}

	/** Its linear gain. */
	public function volume():Float {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_get_volume(value);
		AudioResult.check(result.status, "audio.bus.volume");
		return result.out_volume;
	}

	/** Fades the bus between linear gains over a duration in PCM frames. */
	public function fade(volumeBegin:Float, volumeEnd:Float, durationFrames:Int64):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_fade(value, volumeBegin, volumeEnd, durationFrames),
			"audio.bus.fade");
	}

	/** Fades the bus at an absolute process-wide audio time in PCM frames. */
	public function fadeAt(volumeBegin:Float, volumeEnd:Float, durationFrames:Int64,
			timeFrames:Int64):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_fade_at(value, volumeBegin, volumeEnd, durationFrames,
			timeFrames),
			"audio.bus.fadeAt");
	}

	/** Mutes or unmutes it, keeping its volume. */
	public function setMuted(muted:Bool):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_set_muted(value, muted),
			"audio.bus.setMuted");
	}

	/** Whether it is muted. */
	public function isMuted():Bool {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_is_muted(value);
		AudioResult.check(result.status, "audio.bus.isMuted");
		return result.out_muted;
	}

	/** Configures voice limits for this bus and all descendant buses. */
	public function setConcurrency(options:BusConcurrencyOptions):Void {
		ensureLive();
		if (options == null)
			throw BindingError.invalidArgument("Bus.setConcurrency", "Audio bus concurrency options must not be null");
		AudioResult.check(NativeKitAudio.nk_audio_bus_set_concurrency(value, options.nativeValue()),
			"audio.bus.setConcurrency");
	}

	/** Returns the voice-concurrency policy configured for this bus. */
	public function concurrency():BusConcurrencyOptions {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_get_concurrency(value);
		AudioResult.check(result.status, "audio.bus.concurrency");
		return BusConcurrencyOptions.fromNative(result.out_options);
	}

	/** Appends a low-pass filter to this bus's effect chain. */
	public function addLowPass(cutoffFrequencyHz:Float, ?order:Int):BusEffect {
		ensureLive();
		var actualOrder = order == null ? 2 : order;
		var made = NativeKitAudio.nk_audio_bus_effect_create_low_pass(value, cutoffFrequencyHz,
			actualOrder);
		AudioResult.check(made.status, "audio.bus.addLowPass");
		var effect = new BusEffect(made.out_effect);
		retainEffect(effect);
		return effect;
	}

	/** Appends a high-pass filter to this bus's effect chain. */
	public function addHighPass(cutoffFrequencyHz:Float, ?order:Int):BusEffect {
		ensureLive();
		var actualOrder = order == null ? 2 : order;
		var made = NativeKitAudio.nk_audio_bus_effect_create_high_pass(value, cutoffFrequencyHz,
			actualOrder);
		AudioResult.check(made.status, "audio.bus.addHighPass");
		var effect = new BusEffect(made.out_effect);
		retainEffect(effect);
		return effect;
	}

	/** Appends a feedback delay to this bus's effect chain. */
	public function addDelay(delayFrames:Int, decay:Float):BusEffect {
		ensureLive();
		var made = NativeKitAudio.nk_audio_bus_effect_create_delay(value, delayFrames, decay);
		AudioResult.check(made.status, "audio.bus.addDelay");
		var effect = new BusEffect(made.out_effect);
		retainEffect(effect);
		return effect;
	}

	/** Adds a stereo algorithmic reverb, with a 3-second decay by default. */
	public function addReverb():BusEffect {
		ensureLive();
		var made = NativeKitAudio.nk_audio_bus_effect_create_reverb(value);
		AudioResult.check(made.status, "audio.bus.addReverb");
		var effect = new BusEffect(made.out_effect);
		retainEffect(effect);
		return effect;
	}

	/** Adds a compressor/expander/gate with neutral compression and expansion. */
	public function addDynamics():BusEffect {
		ensureLive();
		var made = NativeKitAudio.nk_audio_bus_effect_create_dynamics(value);
		AudioResult.check(made.status, "audio.bus.addDynamics");
		var effect = new BusEffect(made.out_effect);
		retainEffect(effect);
		return effect;
	}

	/** Attenuates this bus from post-fader key audio without mixing it in. */
	public function addDucking(key:Bus):BusEffect {
		ensureLive();
		if (key == null) throw BindingError.invalidArgument("Bus.addDucking", "Ducking requires a key bus");
		var made = NativeKitAudio.nk_audio_bus_effect_create_ducking(value, key.nativeHandle());
		AudioResult.check(made.status, "audio.bus.addDucking");
		var effect = new BusEffect(made.out_effect);
		retainEffect(effect);
		return effect;
	}

	/** Adds an independent post-fader route to a shared return bus. */
	public function addSend(destination:Bus, volume:Float = 0.0):BusSend {
		ensureLive();
		if (destination == null) throw BindingError.invalidArgument("Bus.addSend",
			"Audio send destination must not be null");
		var made = NativeKitAudio.nk_audio_bus_send_create(value, destination.nativeHandle(), volume);
		AudioResult.check(made.status, "audio.bus.addSend");
		// Applications may dispose borrowed sends while retaining their source bus.
		// Repeated rerouting must not retain every closed wrapper until bus shutdown.
		var index = 0;
		while (index < sends.length) {
			if (sends[index].isDisposed()) sends.splice(index, 1);
			else index++;
		}
		var send = new BusSend(made.out_send);
		sends.push(send);
		return send;
	}

	/** Adds a stereo delay with smoothed controls and tempo synchronization. */
	public function addStereoDelay():BusEffect {
		ensureLive();
		var made = NativeKitAudio.nk_audio_bus_effect_create_stereo_delay(value);
		AudioResult.check(made.status, "audio.bus.addStereoDelay");
		var effect = new BusEffect(made.out_effect);
		retainEffect(effect);
		return effect;
	}

	function retainEffect(effect:BusEffect):Void {
		// Repeated application-owned effect replacement must not grow wrapper retention.
		var index = 0;
		while (index < effects.length) {
			if (effects[index].isDisposed()) effects.splice(index, 1);
			else index++;
		}
		effects.push(effect);
	}

	public function dispose():Void {
		if (disposed)
			return;
		var failure:Null<Exception> = null;
		for (send in sends) {
			try {
				send.dispose();
			} catch (error:Exception) {
				if (failure == null)
					failure = error;
			}
		}
		sends.truncate(0);
		for (effect in effects) {
			try {
				effect.dispose();
			} catch (error:Exception) {
				if (failure == null)
					failure = error;
			}
		}
		effects.truncate(0);
		var status = owned.close();
		disposed = true;
		if (failure != null)
			throw failure;
		if (status != null && status != Result.Ok)
			throw NativeKitStatus.failure(status, "audio.bus.dispose", NativeKit.nk_last_error());
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("Bus.ensureLive", "Audio bus has been disposed");
	}
}
