package haxeon.audio;

import haxeon.platform.BindingError;

import haxeon.audio.DspEnums.DspFilterType;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;

/** Configures the optional filter component of a DSP patch. */
class DspFilterOptions {
	/** The filter, or None. */
	public var type:DspFilterType = DspFilterType.None;

	/** Its cutoff frequency. */
	public var cutoffHz:Float = 0.0;

	/** How much it emphasizes the cutoff. */
	public var resonance:Float = 0.0;
	/** Nonlinear saturation, [0, 1]; zero gives a linear resonance response. */
	public var drive:Float = 0.5;

	/** No filter. */
	public function new() {}

	/** Nominal linear SVF Q, [0.5, 100]. Drive suppresses the measured resonance peak. */
	public function setQ(q:Float):DspFilterOptions {
		if (!q.isFinite() || q < 0.5 || q > 100) throw BindingError.invalidArgument("DspFilterOptions.setQ",
			"SVF Q must be 0.5..100");
		// Daisy's damping is 2*(1-resonance^(1/4)); keep its domain behind the facade.
		resonance = (1 - 0.5 / q).pow(4);
		return this;
	}

	@:allow(haxeon.audio.DspPatchBuilder)
	private function nativeValue():NativeDspFilterOptions {
		var result = new NativeDspFilterOptions();
		result.struct_size = NativeDspFilterOptions.byteSize();
		result.type = type;
		result.cutoff_hz = cutoffHz;
		result.resonance = resonance;
		return result;
	}
}
