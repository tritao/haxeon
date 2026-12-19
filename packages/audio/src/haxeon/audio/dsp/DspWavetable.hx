package haxeon.audio.dsp;

import haxeon.audio.AudioResult;
import haxeon.platform.BindingError;

import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;
import nativekit.ffi.NativeKitTypes;
import std.bytes.Bytes;

/** Owns one immutable, band-limited native wavetable asset. */
class DspWavetable implements Disposable {
	static inline var MIN_SAMPLE_COUNT:Int = 32;
	static inline var MAX_SAMPLE_COUNT:Int = 4096;

	final value:DspWavetableHandle;
	final owned:OwnedDspWavetableHandle;
	var disposed:Bool = false;

	private function new(owned:OwnedDspWavetableHandle) {
		this.owned = owned;
		this.value = owned.borrow();
	}

	/** Creates a wavetable from one periodic cycle of normalized samples. */
	public static function fromSamples(samples:Array<Float>):DspWavetable {
		if (samples == null)
			throw BindingError.invalidArgument("DspWavetable.fromSamples", "DSP wavetable samples must not be null");
		var bytes = Bytes.alloc(samples.length * 4);
		for (index in 0...samples.length)
			bytes.setFloat(index * 4, samples[index]);
		return fromBytes(bytes, samples.length);
	}

	/** Creates a wavetable from native-endian float32 sample storage. */
	public static function fromBytes(samples:Bytes, sampleCount:Int):DspWavetable {
		if (samples == null)
			throw BindingError.invalidArgument("DspWavetable.fromBytes", "DSP wavetable sample bytes must not be null");
		if (sampleCount < MIN_SAMPLE_COUNT || sampleCount > MAX_SAMPLE_COUNT || (sampleCount & (sampleCount - 1)) != 0)
			throw BindingError.invalidArgument("DspWavetable.fromBytes",
				"DSP wavetable sample count must be a power of two between 32 and 4096");
		if (samples.length != sampleCount * 4)
			throw BindingError.invalidArgument("DspWavetable.fromBytes",
				"DSP wavetable sample bytes must contain exactly one float32 per sample");
		var values:Array<Float> = [];
		for (index in 0...sampleCount) values.push(samples.getFloat(index * 4));
		var made = NativeKitAudio.nk_audio_dsp_wavetable_create(values);
		AudioResult.check(made.status, "audio.dsp.wavetable.create");
		return new DspWavetable(made.out_wavetable);
	}

	internal function nativeHandle():DspWavetableHandle {
		ensureLive();
		return value;
	}

	/** Releases the source handle; patches already built from it remain valid. */
	public function dispose():Void {
		if (disposed)
			return;
		var status = owned.close();
		disposed = true;
		if (status != null && status != Result.Ok)
			throw NativeKitStatus.failure(status, "audio.dsp.wavetable.dispose", NativeKit.nk_last_error());
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("DspWavetable.ensureLive", "DSP wavetable has been disposed");
	}
}
