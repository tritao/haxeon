package haxeon.audio.dsp;

import haxeon.audio.AudioResult;
import haxeon.platform.BindingError;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;

/** Typed source configuration, copied when a patch is built. Controls are immutable per patch. */
class DspSourceOptions {
	/** What kind of source it is. */
	public final kind:DspSourceKind;

	/** The samples, for a sample-based source. */
	public var samples:Array<Float> = [];
	final options:NativeDspSourceOptions;

	/** A source of `kind` with the native defaults for that kind. */
	public function new(kind:DspSourceKind) {
		this.kind = kind;
		var made = NativeKitAudio.nk_audio_dsp_source_defaults(kind);
		AudioResult.check(made.status, "audio.dsp.source.defaults");
		options = made.out_options;
	}

	/** Sets `parameter`. Returns these options. */
	public function set(parameter:DspSourceParameter, value:Float):DspSourceOptions {
		var domain = NativeKitAudio.nk_audio_dsp_source_parameter_info(kind, parameter);
		AudioResult.check(domain.status, "audio.dsp.source.parameter");
		if (!value.isFinite()
			|| value < domain.out_minimum || value > domain.out_maximum) {
			throw BindingError.invalidArgument("DspSourceOptions.set", "DSP source parameter is out of range");
		}
		if ((parameter == DspSourceParameter.Resolution
			|| parameter == DspSourceParameter.FirstHarmonic || parameter == DspSourceParameter.RootNote
			|| parameter == DspSourceParameter.Sustain || parameter == DspSourceParameter.SyncEnabled)
			&& value != value.floor().toInt()) {
			throw BindingError.invalidArgument("DspSourceOptions.set",
				"DSP source parameter requires an integer");
		}
		if (parameter == DspSourceParameter.Resolution
			&& value % 4 != 0) {
			throw BindingError.invalidArgument("DspSourceOptions.set",
				"Resonator resolution requires groups of four modes");
		}
		options.set_values(parameter.rawValue, value);
		return this;
	}

	/** The value of `parameter`. */
	public function get(parameter:DspSourceParameter):Float {
		var domain = NativeKitAudio.nk_audio_dsp_source_parameter_info(kind, parameter);
		AudioResult.check(domain.status, "audio.dsp.source.parameter");
		return options.get_values(parameter.rawValue);
	}
	/** Bank: seven registrations; Harmonic: sixteen partials. Normalize nonnegative weights. */
	public function spectrum(weights:Array<Float>):DspSourceOptions {
		var count = kind == DspSourceKind.OscillatorBank ? 7 : kind == DspSourceKind.Harmonic ? 16 : 0;
		if (count == 0 || weights == null || weights.length != count)
			throw BindingError.invalidArgument("DspSourceOptions.spectrum", "Invalid source spectrum length");
		var total:Float = 0;
		for (weight in weights) {
			if (!weight.isFinite() || weight < 0) {
				throw BindingError.invalidArgument("DspSourceOptions.spectrum",
					"Invalid source spectrum weight");
			}
			total += weight;
		}
		if (!total.isFinite() || total <= 0) {
			throw BindingError.invalidArgument("DspSourceOptions.spectrum",
				"Source spectrum must contain positive weight");
		}
		for (i in 0...count) options.set_amplitudes(i, weights[i] / total);
		return this;
	}
	@:allow(haxeon.audio.dsp.DspPatchBuilder) private function nativeValue():NativeDspSourceOptions return options;
}
