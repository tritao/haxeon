package haxeon.audio.dsp;

import haxeon.audio.AudioResult;
import haxeon.platform.BindingError;

import haxeon.audio.dsp.DspEnums.DspModulationDestination;
import haxeon.audio.dsp.DspEnums.DspModulationPolarity;
import haxeon.audio.dsp.DspEnums.DspModulationSource;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;

/** Mutable Haxe-side builder for an immutable native DSP patch. */
class DspPatchBuilder {
	/** Pitched sources are mixed additively in source order. */
	public final oscillators:Array<DspOscillatorOptions> = [new DspOscillatorOptions()];

	/** The noise source. */
	public var noise:DspNoiseOptions = new DspNoiseOptions();

	/** The amplitude envelope. */
	public var envelope:DspEnvelopeOptions = new DspEnvelopeOptions();
	/** Independent brightness envelope; amplitude envelope controls voice lifetime. */
	public var filterEnvelope:DspEnvelopeOptions = new DspEnvelopeOptions();

	/** How far the envelope moves the filter cutoff, in semitones. */
	public var filterEnvelopeAmountSemitones:Float = 0;

	/** Stacked detuned copies of the oscillators. */
	public var unison:DspUnisonOptions = new DspUnisonOptions();

	/** The filter. */
	public var filter:DspFilterOptions = new DspFilterOptions();

	/** The low-frequency oscillator. */
	public var lfo:DspLfoOptions = new DspLfoOptions();
	/** Optional second and third LFOs, addressed by Lfo2 and Lfo3 routes. */
	public final additionalLfos:Array<DspLfoOptions> = [];

	/** The patch's output gain. */
	public var gain:Float = 1.0;

	/** How notes connect. */
	public var articulation:DspArticulationOptions = new DspArticulationOptions();
	/** Optional specialized generator, sharing this patch envelope and filter. */
	public var source:Null<DspSourceOptions>;

	/** The modulation routes. */
	public final routes:Array<DspModulationRoute> = [];

	/** A builder with the defaults. */
	public function new() {}

	/** Appends a pitched source and returns this builder for fluent construction. */
	public function addOscillator(?oscillator:DspOscillatorOptions):DspPatchBuilder {
		if (oscillators.length >= NativeKitAudioConstants.NK_AUDIO_DSP_MAX_OSCILLATORS)
			throw BindingError.invalidArgument("DspPatchBuilder.addOscillator", "DSP patch oscillator limit exceeded");
		oscillators.push(oscillator == null ? new DspOscillatorOptions() : oscillator);
		return this;
	}

	/** Adds another independent LFO; existing lfo is always the first source. */
	public function addLfo(?options:DspLfoOptions):DspPatchBuilder {
		if (additionalLfos.length >= NativeKitAudioConstants.NK_AUDIO_DSP_MAX_LFOS - 1)
			throw BindingError.invalidArgument("DspPatchBuilder.addLfo", "DSP patch LFO limit exceeded");
		additionalLfos.push(options == null ? new DspLfoOptions() : options);
		return this;
	}

	/** Appends a route and returns this builder for fluent patch construction. */
	public function addRoute(route:DspModulationRoute):DspPatchBuilder {
		if (route == null)
			throw BindingError.invalidArgument("DspPatchBuilder.addRoute", "DSP modulation route must not be null");
		if (routes.length >= NativeKitAudioConstants.NK_AUDIO_DSP_MAX_MODULATION_ROUTES)
			throw BindingError.invalidArgument("DspPatchBuilder.addRoute", "DSP patch modulation route limit exceeded");
		routes.push(route);
		return this;
	}

	/** Convenience form of addRoute(). */
	public function modulate(source:DspModulationSource,
			destination:DspModulationDestination, amount:Float,
			?polarity:DspModulationPolarity, oscillatorIndex:Int = 0,
			sourceOscillatorIndex:Int = 0):DspPatchBuilder {
		return addRoute(new DspModulationRoute(source, destination, amount, polarity, oscillatorIndex,
			sourceOscillatorIndex));
	}

	/** Convenience form for one oscillator operator routing into another. */
	public function operatorModulate(sourceOscillatorIndex:Int,
			destination:DspModulationDestination, targetOscillatorIndex:Int,
			amount:Float, ?polarity:DspModulationPolarity):DspPatchBuilder {
		return modulate(DspModulationSource.Oscillator, destination, amount, polarity,
			targetOscillatorIndex, sourceOscillatorIndex);
	}

	/** Materializes the current builder state into an immutable native patch. */
	public function build():DspPatch {
		if (oscillators == null || noise == null || envelope == null || filter == null || lfo == null
			|| filterEnvelope == null || unison == null || articulation == null)
			throw BindingError.invalidArgument("DspPatchBuilder.build", "DSP patch components must not be null");
		if (oscillators.length > NativeKitAudioConstants.NK_AUDIO_DSP_MAX_OSCILLATORS)
			throw BindingError.invalidArgument("DspPatchBuilder.build", "DSP patch oscillator limit exceeded");
		var options = new NativeDspPatchOptions {
			struct_size = NativeDspPatchOptions.byteSize(),
			oscillator_count = oscillators.length
		};
		for (index in 0...oscillators.length) {
			if (oscillators[index] == null)
				throw BindingError.invalidArgument("DspPatchBuilder.build", "DSP patch oscillators must not be null");
			options.set_oscillators(index, oscillators[index].nativeValue());
		}
		options.set_noise(noise.nativeValue());
		options.set_envelope(envelope.nativeValue());
		options.set_filter(filter.nativeValue());
		options.gain = gain;
		options.set_lfo(lfo.nativeValue());
		for (index in 0...routes.length)
			options.set_routes(index, routes[index].nativeValue());
		options.route_count = routes.length;
		var voice = new NativeDspVoiceOptions {
			struct_size = NativeDspVoiceOptions.byteSize(),
			unison_count = unison.count,
			unison_detune_cents = unison.detuneCents,
			unison_stereo_spread = unison.stereoSpread
		};
		voice.set_filter_envelope(filterEnvelope.nativeValue());
		voice.filter_envelope_amount_semitones = filterEnvelopeAmountSemitones;
		voice.filter_drive = filter.drive;
		voice.monophonic = articulation.monophonic ? 1 : 0;
		voice.legato = articulation.legato ? 1 : 0;
		voice.glide_seconds = articulation.glideSeconds;
		voice.accent_gain = articulation.accentGain;
		voice.accent_filter_semitones = articulation.accentFilterSemitones;
		voice.accent_velocity_threshold = articulation.accentVelocityThreshold;
		if (additionalLfos.length >= NativeKitAudioConstants.NK_AUDIO_DSP_MAX_LFOS)
			throw BindingError.invalidArgument("DspPatchBuilder.build", "DSP patch LFO limit exceeded");
		for (index in 0...additionalLfos.length) {
			if (additionalLfos[index] == null) throw BindingError.invalidArgument("DspPatchBuilder.build",
				"DSP LFO must not be null");
			voice.set_additional_lfos(index, additionalLfos[index].nativeValue());
		}
		voice.additional_lfo_count = additionalLfos.length;
		var sampled = source;
		if (sampled != null) {
			var made = NativeKitAudio.nk_audio_dsp_patch_create_source_extended(options, voice, sampled.nativeValue(),
				sampled.samples);
			AudioResult.check(made.status, "audio.dsp.patch.buildSource");
			return new DspPatch(made.out_patch);
		}
		var made = NativeKitAudio.nk_audio_dsp_patch_create_extended(options, voice);
		AudioResult.check(made.status, "audio.dsp.patch.build");
		return new DspPatch(made.out_patch);
	}
}
