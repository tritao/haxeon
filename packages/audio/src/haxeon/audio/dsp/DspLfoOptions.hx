package haxeon.audio.dsp;

import haxeon.audio.dsp.DspEnums.DspLfoMode;
import haxeon.audio.dsp.DspEnums.DspWaveform;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;

/** Configures the optional LFO component of a DSP patch. */
class DspLfoOptions {
	/** Its wave shape. */
	public var waveform:DspWaveform = DspWaveform.Sine;

	/** Whether it restarts with each note or runs freely. */
	public var mode:DspLfoMode = DspLfoMode.Retrigger;

	/** Its frequency. */
	public var rateHz:Float = 0.0;

	/** Where in its cycle it starts, from 0 to 1. */
	public var phase:Float = 0.0;

	/** A stopped sine LFO. */
	public function new() {}

	@:allow(haxeon.audio.dsp.DspPatchBuilder)
	private function nativeValue():NativeDspLfoOptions {
		var result = new NativeDspLfoOptions {
			struct_size = NativeDspLfoOptions.byteSize(),
			waveform = waveform,
			mode = mode,
			rate_hz = rateHz,
			phase = phase
		};
		return result;
	}
}
