package haxeon.audio.dsp;

import haxeon.audio.AudioResult;
import haxeon.platform.BindingError;

import haxeon.audio.dsp.DspEnums.DspOscillatorParameter;
import haxeon.audio.dsp.DspEnums.DspParameter;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;
import nativekit.ffi.NativeKitTypes;

/** Engine-owned DSP instrument instance created from an immutable patch. */
class DspInstrument implements Disposable {
	final value:DspInstrumentHandle;
	final owned:OwnedDspInstrumentHandle;
	var disposed:Bool = false;

	@:allow(haxeon.audio.dsp.DspEngine)
	private function new(owned:OwnedDspInstrumentHandle) {
		this.owned = owned;
		this.value = owned.borrow();
	}

	internal function nativeHandle():DspInstrumentHandle {
		ensureLive();
		return value;
	}

	/** Future notes release peers in this engine-local group; zero disables choking. */
	public function setChokeGroup(group:Int):Void {
		ensureLive();
		if (group < 0 || group > 255) throw BindingError.invalidArgument("DspInstrument.setChokeGroup",
			"Choke group must be 0..255");
		AudioResult.check(NativeKitAudio.nk_audio_dsp_instrument_set_choke_group(value, group),
			"audio.dsp.instrument.chokeGroup");
	}

	/** Sets an instrument parameter between render calls. */
	public function setParameter(parameter:DspParameter, value:Float):Void {
		ensureLive();
		AudioResult.check(NativeKitAudio.nk_audio_dsp_instrument_set_parameter(this.value,
			parameter, value), "audio.dsp.instrument.setParameter");
	}

	/** Sets one oscillator-specific parameter between render calls. */
	public function setOscillatorParameter(oscillatorIndex:Int, parameter:DspOscillatorParameter,
			value:Float):Void {
		ensureLive();
		if (oscillatorIndex < 0)
			throw BindingError.invalidArgument("DspInstrument.setOscillatorParameter",
				"DSP oscillator parameter index must not be negative");
		AudioResult.check(NativeKitAudio.nk_audio_dsp_instrument_set_oscillator_parameter(this.value,
			oscillatorIndex, parameter, value), "audio.dsp.instrument.setOscillatorParameter");
	}

	/** Reads the current value of an instrument parameter. */
	public function parameter(parameter:DspParameter):Float {
		ensureLive();
		var result = NativeKitAudio.nk_audio_dsp_instrument_get_parameter(this.value, parameter);
		AudioResult.check(result.status, "audio.dsp.instrument.parameter");
		return result.out_value;
	}

	/** Reads one oscillator-specific parameter. */
	public function oscillatorParameter(oscillatorIndex:Int, parameter:DspOscillatorParameter):Float {
		ensureLive();
		if (oscillatorIndex < 0)
			throw BindingError.invalidArgument("DspInstrument.oscillatorParameter",
				"DSP oscillator parameter index must not be negative");
		var result = NativeKitAudio.nk_audio_dsp_instrument_get_oscillator_parameter(this.value,
			oscillatorIndex, parameter);
		AudioResult.check(result.status, "audio.dsp.instrument.oscillatorParameter");
		return result.out_value;
	}

	public function dispose():Void {
		if (disposed)
			return;
		var status = owned.close();
		disposed = true;
		if (status != null && status != Result.Ok)
			throw NativeKitStatus.failure(status, "audio.dsp.instrument.dispose", NativeKit.nk_last_error());
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("DspInstrument.ensureLive", "DSP instrument has been disposed");
	}
}
