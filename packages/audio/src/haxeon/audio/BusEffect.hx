package haxeon.audio;

import haxeon.audio.dsp.DspEngine;
import haxeon.platform.BindingError;

import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;
import nativekit.ffi.NativeKitTypes;

/** One processing node in a mixer bus's ordered effect chain. */
class BusEffect implements Disposable {
	final value:BusEffectHandle;
	final owned:OwnedBusEffectHandle;
	var disposed:Bool = false;

	@:allow(haxeon.audio.Bus)
	private function new(owned:OwnedBusEffectHandle) {
		this.owned = owned;
		this.value = owned.borrow();
	}

	internal function nativeHandle():BusEffectHandle {
		ensureLive();
		return value;
	}

	/** Latest applied linear duck gain; read without altering the audio envelope. */
	public function duckGain():Float {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_duck_gain(value);
		AudioResult.check(result.status, "audio.busEffect.duckGain");
		return result.out_gain;
	}

	/** Which effect it is. */
	public function type():EffectType {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_type(value);
		AudioResult.check(result.status, "audio.busEffect.type");
		return result.out_type;
	}

	/** Native clock binding; tempo continues to follow music during UI stalls. */
	public function followTransportTempo(engine:DspEngine, beats:Float = 0.5):Void {
		ensureLive();
		if (engine == null) throw BindingError.invalidArgument("BusEffect.followTransportTempo",
			"Transport tempo requires a DSP engine");
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_bind_dsp_tempo(value,
			engine.nativeHandle(), beats), "audio.busEffect.followTransportTempo");
	}

	/** Turns it on or off; off passes the signal through. */
	public function setEnabled(enabled:Bool):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_enabled(value, enabled),
			"audio.busEffect.setEnabled");
	}

	/** Whether it is on. */
	public function isEnabled():Bool {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_is_enabled(value);
		AudioResult.check(result.status, "audio.busEffect.isEnabled");
		return result.out_enabled;
	}

	/** Returns this effect's zero-based position in its bus chain. */
	public function position():Int {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_position(value);
		AudioResult.check(result.status, "audio.busEffect.position");
		return result.out_position;
	}

	/** Moves this effect to a zero-based position in its bus chain. */
	public function setPosition(position:Int):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_position(value, position),
			"audio.busEffect.setPosition");
	}

	/** Sets a low-pass filter's cutoff and order. */
	public function setLowPass(cutoffFrequencyHz:Float, order:Int):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_low_pass(value, cutoffFrequencyHz, order),
			"audio.busEffect.setLowPass");
	}

	/** A low-pass filter's settings. */
	public function lowPass():FilterSettings {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_low_pass(value);
		AudioResult.check(result.status, "audio.busEffect.lowPass");
		return new FilterSettings(result.out_cutoff_frequency_hz, result.out_order);
	}

	/** Sets a high-pass filter's cutoff and order. */
	public function setHighPass(cutoffFrequencyHz:Float, order:Int):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_high_pass(value, cutoffFrequencyHz, order),
			"audio.busEffect.setHighPass");
	}

	/** A high-pass filter's settings. */
	public function highPass():FilterSettings {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_high_pass(value);
		AudioResult.check(result.status, "audio.busEffect.highPass");
		return new FilterSettings(result.out_cutoff_frequency_hz, result.out_order);
	}

	/** Sets how loud a delay's echoes are. */
	public function setDelayWet(wet:Float):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_delay_wet(value, wet),
			"audio.busEffect.setDelayWet");
	}

	/** How loud the echoes are. */
	public function delayWet():Float {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_delay_wet(value);
		AudioResult.check(result.status, "audio.busEffect.delayWet");
		return result.out_wet;
	}

	/** Sets how loud a delay's direct signal is. */
	public function setDelayDry(dry:Float):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_delay_dry(value, dry),
			"audio.busEffect.setDelayDry");
	}

	/** How loud the direct signal is. */
	public function delayDry():Float {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_delay_dry(value);
		AudioResult.check(result.status, "audio.busEffect.delayDry");
		return result.out_dry;
	}

	/** Sets how much each echo keeps of the last. */
	public function setDelayDecay(decay:Float):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_delay_decay(value, decay),
			"audio.busEffect.setDelayDecay");
	}

	/** How much each echo keeps. */
	public function delayDecay():Float {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_delay_decay(value);
		AudioResult.check(result.status, "audio.busEffect.delayDecay");
		return result.out_decay;
	}

	/** Sets delay tempo and duration in quarter-note beats as one validated update. */
	public function setDelayTempo(bpm:Float, beats:Float):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_delay_tempo(value, bpm, beats),
			"audio.busEffect.setDelayTempo");
	}

	/** Sets a processor parameter; values are range-checked and changes smoothed. */
	public function setParameter(parameter:EffectParameter, value:Float):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_set_parameter(this.value, parameter, value),
			"audio.busEffect.setParameter");
	}

	/** Returns the target value, rather than its intermediate smoothed value. */
	public function parameter(parameter:EffectParameter):Float {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_parameter(value, parameter);
		AudioResult.check(result.status, "audio.busEffect.parameter");
		return result.out_value;
	}

	/** Clears processor state/tails at its next processing block. */
	public function reset():Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_bus_effect_reset(value), "audio.busEffect.reset");
	}

	/** How many frames the effect delays the signal by. */
	public function latencyFrames():Int {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_latency(value);
		AudioResult.check(result.status, "audio.busEffect.latency");
		return result.out_frames;
	}

	/** Estimated frames to decay to -60 dB. */
	public function tailFrames():Int {
		ensureLive();
		var result = NativeKitAudio.nk_audio_bus_effect_get_tail(value);
		AudioResult.check(result.status, "audio.busEffect.tail");
		return result.out_frames;
	}

	/** Removes this effect from its bus, or marks it released with its parent bus. */
	public function dispose():Void {
		if (disposed)
			return;
		var status = owned.close();
		disposed = true;
		if (status != null && status != Result.Ok)
			throw NativeKitStatus.failure(status, "audio.busEffect.dispose", NativeKit.nk_last_error());
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("BusEffect.ensureLive", "Audio bus effect has been disposed");
	}
}
