package haxeon.audio.dsp;

import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;

/** Configures the additive white-noise component of a DSP patch. */
class DspNoiseOptions {
	/** The noise level, from 0. */
	public var level:Float = 0.0;

	/** No noise. */
	public function new() {}

	@:allow(haxeon.audio.dsp.DspPatchBuilder)
	private function nativeValue():NativeDspNoiseOptions {
		var result = new NativeDspNoiseOptions {struct_size = NativeDspNoiseOptions.byteSize(), level = level};
		return result;
	}
}
