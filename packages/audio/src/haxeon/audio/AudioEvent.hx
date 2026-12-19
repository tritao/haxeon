package haxeon.audio;

import haxeon.platform.NativeKitError;
import nativekit.ffi.NativeKitTypes.Handle;

/** Lifecycle, completion, concurrency, and device events emitted by the audio module. */
enum AudioEvent {
	/** An audio clip loaded. */
	ClipReady(source:Handle, request:Int64);

	/** An audio clip failed to load. */
	ClipLoadFailed(source:Handle, request:Int64, error:NativeKitError);

	/** An audio voice finished loading. */
	VoiceReady(source:Handle);

	/** An audio voice failed to load. */
	VoiceLoadFailed(source:Handle, error:NativeKitError);

	/** An audio voice reached its end. */
	VoiceComplete(source:Handle);

	/** An audio voice was stopped to make room for another. */
	VoiceStolen(source:Handle);

	/** An audio voice went silent to make room, keeping its place. */
	VoiceVirtualized(source:Handle);

	/** A virtualized audio voice became audible again. */
	VoiceResumed(source:Handle);

	/** A streaming audio voice failed to read its source. */
	VoiceStreamFailed(source:Handle, error:NativeKitError);

	/** The audio device started. */
	DeviceStarted;

	/** The audio device stopped. */
	DeviceStopped;

	/** The audio device's output route changed. */
	DeviceRerouted;

	/** Another app or a call interrupted audio. */
	DeviceInterruptionBegan;

	/** The audio interruption ended. */
	DeviceInterruptionEnded;
}
