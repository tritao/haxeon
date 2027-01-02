package haxeon.audio.dsp;

import haxeon.audio.dsp.DspEnums.DspOscillatorParameter;
import haxeon.audio.dsp.DspEnums.DspParameter;

import haxeon.platform.BindingError;

import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;

/** One sample-accurate operation applied during a DSP render block. */
class DspEvent {
	/** Sample offset used to merge/sort events before rendering or scheduling. */
	public final frameOffset:Int;
	final parameterValue:Null<DspParameter>;
	final oscillatorParameterValue:Null<DspOscillatorParameter>;

	private function new(final kind:DspEventKind, frameOffset:Int, final instrument:Null<DspInstrument>,
			final voiceId:Int, final note:Int,
			final velocity:Float,
			?parameter:DspParameter, ?oscillatorParameter:DspOscillatorParameter, final value:Float = 0.0,
			final oscillatorIndex:Int = 0,
			final endValue:Float = 0.0, final durationFrames:Int = 0) {
		if (frameOffset < 0)
			throw BindingError.invalidArgument("DspEvent.new", "DSP event frame offset must not be negative");
		this.frameOffset = frameOffset;
		this.parameterValue = parameter;
		this.oscillatorParameterValue = oscillatorParameter;
	}

	/** Starts a voice at an inclusive MIDI note and normalized velocity.
	 * Reusing a sounding identity restarts its note and retriggered LFO phases
	 * through a five-millisecond stereo continuity bridge. It replaces that
	 * voice; use distinct identities for notes that should overlap.
	 */
	public static function noteOn(instrument:DspInstrument, voiceId:Int, note:Int,
			velocity:Float = 1.0, frameOffset:Int = 0):DspEvent {
		if (instrument == null)
			throw BindingError.invalidArgument("DspEvent.noteOn", "DSP note-on instrument must not be null");
		return DspEvent(DspEventKind.NoteOn, frameOffset, instrument,
			voiceId, note, velocity);
	}

	/** Releases a voice identity at an exact frame offset. */
	public static function noteOff(voiceId:Int, frameOffset:Int = 0):DspEvent
		return DspEvent(DspEventKind.NoteOff, frameOffset, null,
			voiceId, 0, 0.0);

	/** Changes an instrument parameter at an exact frame offset. */
	public static function parameter(instrument:DspInstrument, parameter:DspParameter, value:Float,
			frameOffset:Int = 0):DspEvent {
		if (instrument == null)
			throw BindingError.invalidArgument("DspEvent.parameter", "DSP parameter instrument must not be null");
		return DspEvent(DspEventKind.Parameter, frameOffset, instrument, 0, 0, 0.0, parameter, null, value);
	}

	/** Changes one parameter of an oscillator source at an exact frame offset. */
	public static function oscillatorParameter(instrument:DspInstrument, oscillatorIndex:Int,
			parameter:DspOscillatorParameter, value:Float,
			frameOffset:Int = 0):DspEvent {
		if (instrument == null) {
			throw BindingError.invalidArgument("DspEvent.oscillatorParameter",
				"DSP oscillator parameter instrument must not be null");
		}
		if (oscillatorIndex < 0) {
			throw BindingError.invalidArgument("DspEvent.oscillatorParameter",
				"DSP oscillator parameter index must not be negative");
		}
		return DspEvent(DspEventKind.OscillatorParameter, frameOffset, instrument, 0, 0, 0.0, null, parameter,
			value, oscillatorIndex);
	}

	/** Linearly changes an instrument parameter over exact audio frames. */
	public static function parameterRamp(instrument:DspInstrument, parameter:DspParameter, startValue:Float,
			endValue:Float, durationFrames:Int,
			frameOffset:Int = 0):DspEvent {
		if (instrument == null) {
			throw BindingError.invalidArgument("DspEvent.parameterRamp",
				"DSP parameter ramp instrument must not be null");
		}
		validateRampDuration(durationFrames);
		if (parameter == DspParameter.Waveform)
			throw BindingError.invalidArgument("DspEvent.parameterRamp", "DSP parameter ramp cannot target a waveform");
		return DspEvent(DspEventKind.ParameterRamp, frameOffset, instrument, 0, 0, 0.0, parameter, null, startValue,
			0, endValue,
			durationFrames);
	}

	/** Linearly changes one parameter of an oscillator source over exact audio frames. */
	public static function oscillatorParameterRamp(instrument:DspInstrument, oscillatorIndex:Int,
			parameter:DspOscillatorParameter,
			startValue:Float, endValue:Float, durationFrames:Int, frameOffset:Int = 0):DspEvent {
		if (instrument == null) {
			throw BindingError.invalidArgument("DspEvent.oscillatorParameterRamp",
				"DSP oscillator parameter ramp instrument must not be null");
		}
		if (oscillatorIndex < 0) {
			throw BindingError.invalidArgument("DspEvent.oscillatorParameterRamp",
				"DSP oscillator parameter ramp index must not be negative");
		}
		if (parameter == DspOscillatorParameter.Waveform) {
			throw BindingError.invalidArgument("DspEvent.oscillatorParameterRamp",
				"DSP parameter ramp cannot target a waveform");
		}
		validateRampDuration(durationFrames);
		return DspEvent(DspEventKind.OscillatorParameterRamp, frameOffset, instrument, 0, 0, 0.0, null, parameter,
			startValue,
			oscillatorIndex, endValue, durationFrames);
	}

	static function validateRampDuration(durationFrames:Int):Void {
		if (durationFrames <= 0) {
			throw BindingError.invalidArgument("DspEvent.validateRampDuration",
				"DSP parameter ramp duration must be positive");
		}
	}

	@:allow(haxeon.audio.dsp.DspEngine)
	private function writeInto(target:NativeDspEventBuffer, index:Int):Void {
		target.set_struct_size(index, NativeDspEvent.byteSize());
		target.set_kind(index, kind);
		target.set_frame_offset(index, frameOffset);
		target.set_instrument(index, instrument == null ? DspInstrumentHandle.invalid() : instrument.nativeHandle());
		target.set_voice_id(index, voiceId);
		target.set_note(index, note);
		target.set_velocity(index, velocity);
		// Each kind reads only its own parameter field; the other stays zero.
		if (parameterValue != null)
			target.set_parameter(index, parameterValue);
		if (oscillatorParameterValue != null)
			target.set_oscillator_parameter(index, oscillatorParameterValue);
		target.set_oscillator_index(index, oscillatorIndex);
		target.set_value(index, value);
		target.set_end_value(index, endValue);
		target.set_duration_frames(index, durationFrames);
	}
}
