import haxeon.audio.dsp.DspEngine;
import haxeon.audio.dsp.DspEngineOptions;
import haxeon.audio.dsp.DspEnums.DspFilterType;
import haxeon.audio.dsp.DspEnums.DspLfoMode;
import haxeon.audio.dsp.DspEnums.DspModulationDestination;
import haxeon.audio.dsp.DspEnums.DspModulationPolarity;
import haxeon.audio.dsp.DspEnums.DspModulationSource;
import haxeon.audio.dsp.DspEnums.DspOscillatorParameter;
import haxeon.audio.dsp.DspEnums.DspParameter;
import haxeon.audio.dsp.DspEnums.DspWaveform;
import haxeon.audio.dsp.DspEvent;
import haxeon.audio.dsp.DspInstrument;
import haxeon.audio.dsp.DspOscillatorOptions;
import haxeon.audio.dsp.DspPatch;
import haxeon.audio.dsp.DspPatchBuilder;
import haxeon.audio.dsp.DspRenderTarget;
import haxeon.audio.dsp.DspSourceKind;
import haxeon.audio.dsp.DspSourceOptions;
import haxeon.audio.dsp.DspSourceParameter;
import haxeon.audio.dsp.DspWavetable;
import haxeon.platform.core.Runtime;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;
import std.memory.Collector;

/** Public DSP names expose the projected native enum types and raw values. */
@:test function enumRawValues():Void {
	var parameter:DspParameter = DspParameter.FilterCutoffHz;
	var waveform:DspWaveform = DspWaveform.Saw;
	var filter:DspFilterType = DspFilterType.SvfLowPass;
	var lfo:DspLfoMode = DspLfoMode.FreeRunning;
	var source:DspModulationSource = DspModulationSource.FilterEnvelope;
	var destination:DspModulationDestination = DspModulationDestination.Pan;
	var polarity:DspModulationPolarity = DspModulationPolarity.Unipolar;
	var sourceKind:DspSourceKind = DspSourceKind.Fm2;
	var sourceParameter:DspSourceParameter = DspSourceParameter.Ratio;
	if (parameter.rawValue != 7 || waveform.rawValue != 2 || filter.rawValue != 1 || lfo.rawValue != 1
		|| source.rawValue != 3
		|| destination.rawValue != 6 || polarity.rawValue != 1 || sourceKind.rawValue != 1
		|| sourceParameter.rawValue != 0) {
		throw new Exception("DSP enum raw value changed");
	}
}

/** A DSP engine renders patches, wavetables and modulation offline. */
@:test function engine():Void {
	// Engines are created through NativeKit, which a runtime initializes.
	scoped var runtime = Runtime.startHeadless();
	var engine:Null<DspEngine> = null;
	var patch:Null<DspPatch> = null;
	var instrument:Null<DspInstrument> = null;
	var wavetable:Null<DspWavetable> = null;
	try {
		var options = new DspEngineOptions {sampleRate = 48000, channels = 1, blockSize = 64, maxVoices = 4};
		engine = DspEngine.create(options);
		var samples:Array<Float> = [];
		for (index in 0...32)
			samples.push((2.0 * Float.PI * index / 32.0).sin());
		wavetable = DspWavetable.fromSamples(samples);
		var builder = DspPatch.builder();
		builder.oscillators[0].wavetable = wavetable;
		builder.oscillators[0].phase = 0.125;
		var detuned = new DspOscillatorOptions {waveform = DspWaveform.Triangle, level = 0.25, detuneCents = 7.0};
		builder.addOscillator(detuned);
		builder.gain = 0.75;
		builder.lfo.rateHz = 5.0;
		builder.modulate(DspModulationSource.Lfo, DspModulationDestination.PitchSemitones, 2.0,
			DspModulationPolarity.Bipolar);
		builder.modulate(DspModulationSource.Lfo, DspModulationDestination.OscillatorLevel, 0.25,
			DspModulationPolarity.Unipolar, 2);
		builder.modulate(DspModulationSource.Envelope, DspModulationDestination.OscillatorPhase, 0.05,
			DspModulationPolarity.Bipolar, 1);
		builder.operatorModulate(1, DspModulationDestination.OscillatorFrequencyHz, 2, 100.0,
			DspModulationPolarity.Bipolar);
		builder.operatorModulate(1, DspModulationDestination.OscillatorPhase, 2, 0.05,
			DspModulationPolarity.Bipolar);
		builder.modulate(DspModulationSource.Envelope, DspModulationDestination.FilterCutoffHz, 400.0,
			DspModulationPolarity.Unipolar);
		patch = builder.build();
		instrument = patch.createInstrument(engine);
		wavetable.dispose();
		wavetable = null;
		instrument.setOscillatorParameter(1, DspOscillatorParameter.Level, 0.2);
		if ((instrument.oscillatorParameter(1, DspOscillatorParameter.Level) - 0.2).abs() > 0.0001)
			throw new Exception("Haxe DSP oscillator parameter did not round-trip");
		instrument.setParameter(DspParameter.Gain, 0.5);
		if (instrument.parameter(DspParameter.Gain) != 0.5)
			throw new Exception("Haxe DSP instrument parameter did not round-trip");
		var target = new DspRenderTarget(64, 1);
		engine.render(target, [
			DspEvent.noteOn(instrument, 7, 69),
			DspEvent.oscillatorParameter(instrument, 1, DspOscillatorParameter.Phase, 0.25, 16),
			DspEvent.parameter(instrument, DspParameter.Gain, 0.0, 32)
		]);
		var renderedSamples = target.samples;
		var containsSignal = false;
		for (index in 0...32) {
			if (renderedSamples.getInt32(index * 4) != 0)
				containsSignal = true;
		}
		if (!containsSignal)
			throw new Exception("Haxe DSP render did not produce a signal");
		if (renderedSamples.getInt32(48 * 4) != 0)
			throw new Exception("Haxe DSP parameter event did not apply at its frame offset");
		engine.render(target, [DspEvent.parameterRamp(instrument, DspParameter.Gain, 0.0, 0.5, 64)]);
		if (instrument.parameter(DspParameter.Gain) != 0.5)
			throw new Exception("Haxe DSP parameter ramp did not reach its end value");
		var steadyEvents = [
			DspEvent.parameter(instrument, DspParameter.Gain, 0.5, 0),
			DspEvent.oscillatorParameter(instrument, 1, DspOscillatorParameter.Phase, 0.25, 16)
		];
		engine.render(target, steadyEvents);
		var beforeRender = Collector.allocatedBytes();
		for (_ in 0...200)
			engine.render(target, steadyEvents);
		var renderDelta = Collector.allocatedBytes() - beforeRender;
		if (renderDelta > 1024)
			throw new Exception('Packed DSP render should allocate nothing in steady state, allocated ${renderDelta} bytes');
		engine.render(target, [DspEvent.noteOff(7)]);
		var capabilities = engine.capabilities();
		if (!capabilities.contains(DspCapabilities.Wavetable)
			|| !capabilities.contains(DspCapabilities.Lfo)
			|| !capabilities.contains(DspCapabilities.Modulation)) {
			throw new Exception("Haxe DSP capabilities omitted modulation support");
		}
	} catch (error:Exception) {
		instrument?.dispose();
		patch?.dispose();
		wavetable?.dispose();
		engine?.dispose();
		throw error;
	}
	instrument?.dispose();
	patch?.dispose();
	wavetable?.dispose();
	engine?.dispose();
}

function reject(action:() -> Void):Void {
	var rejected = false;
	try action() catch (_:Exception) rejected = true;
	if (!rejected) throw new Exception("Invalid DaisySP configuration was accepted");
}
/** DaisySP sources check their controls and render through the engine. */
@:test function daisySources():Void {
	// Engines are created through NativeKit, which a runtime initializes.
	scoped var runtime = Runtime.startHeadless();
	var fm = new DspSourceOptions(DspSourceKind.Fm2).set(DspSourceParameter.Ratio, 3).set(DspSourceParameter.Index,
		7);
	if (fm.get(DspSourceParameter.Ratio) != 3
		|| fm.get(DspSourceParameter.Index) != 7) {
		throw new Exception("DaisySP source controls did not round-trip");
	}
	reject(() -> {
		fm.set(DspSourceParameter.Damping, 0.5);
	});
	reject(() -> {
		fm.set(DspSourceParameter.Ratio, -1);
	});
	var resonator = new DspSourceOptions(DspSourceKind.Resonator);
	reject(() -> {
		resonator.set(DspSourceParameter.Resolution, 5);
	});
	var bank = new DspSourceOptions(DspSourceKind.OscillatorBank);
	reject(() -> {
		bank.spectrum([0, 0, 0, 0, 0, 0, 0]);
	});
	bank.spectrum([1, 1, 1, 1, 1, 1, 1]);
	var options = new DspEngineOptions {channels = 1, blockSize = 256, maxVoices = 2};
	var engine = DspEngine.create(options);
	try {
		for (kind in 1...25) {
			var source = new DspSourceOptions(cast kind);
			if (kind == 24) source.samples = [for (i in 0...97) 0.5 * (i * 0.1).sin()];
			var builder = new DspPatchBuilder {source = source, gain = 0.2};
			var patch = builder.build();
			var instrument = engine.createInstrument(patch);
			patch.dispose();
			var target = new DspRenderTarget(256, 1);
			engine.render(target, [DspEvent.noteOn(instrument, kind, 60)]);
			for (i in 0...256) {
				if (!target.samples.getFloat(i * 4).isFinite())
					throw new Exception("Nonfinite DaisySP managed render");
			}
			engine.render(target, [DspEvent.noteOff(kind)]);
			for (_ in 0...40) engine.render(target, []);
			instrument.dispose();
		}
	} catch (error:Exception) {
		engine.dispose();
		throw error;
	}
	engine.dispose();
}
