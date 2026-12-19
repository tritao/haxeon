package haxeon.audio;

import haxeon.audio.spatial.Cone;
import haxeon.audio.spatial.Vector3;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;

import nativekit.ffi.NativeKitAudio;
import nativekit.ffi.NativeKitAudioTypes;

/** Process-wide NativeKit audio mixer controls. */
class Mixer {
	/** Configures the process-wide playback device before the first audio use, or answers why it cannot be. */
	public static function configureDevice(options:DeviceOptions):Result<Void, NativeKitError> {
		if (options == null)
			throw BindingError.invalidArgument("Mixer.configureDevice", "Audio device options must not be null");
		return NativeKitStatus.result(NativeKitAudio.nk_audio_device_configure(options.nativeValue()),
			"audio.device.configure", NativeKit.nk_last_error());
	}

	/** Returns the number of currently enumerated playback devices. */
	public static function deviceCount():Int {
		var result = NativeKitAudio.nk_audio_device_get_count();
		AudioResult.check(result.status, "audio.device.count");
		return result.out_count;
	}

	/** Returns a currently enumerated playback device name. */
	public static function deviceName(index:Int):String {
		var result = NativeKitAudio.nk_audio_device_get_name(index);
		AudioResult.check(result.status, "audio.device.name");
		return result.buffer.sub(0, result.buffer.length - 1).toString();
	}

	/** Returns whether a currently enumerated playback device is the backend default. */
	public static function deviceIsDefault(index:Int):Bool {
		var result = NativeKitAudio.nk_audio_device_is_default(index);
		AudioResult.check(result.status, "audio.device.isDefault");
		return result.out_default;
	}

	/** Starts the process-wide audio playback device, or answers why it cannot start (`Unsupported` with no device). */
	public static function startDevice():Result<Void, NativeKitError>
		return NativeKitStatus.result(NativeKitAudio.nk_audio_device_start(), "audio.device.start",
			NativeKit.nk_last_error());

	/** Stops the process-wide audio playback device without destroying the graph. */
	public static function stopDevice():Void
		AudioResult.check(NativeKitAudio.nk_audio_device_stop(), "audio.device.stop");

	/** Restarts the process-wide audio playback device, or answers why it cannot. */
	public static function restartDevice():Result<Void, NativeKitError>
		return NativeKitStatus.result(NativeKitAudio.nk_audio_device_restart(), "audio.device.restart",
			NativeKit.nk_last_error());

	/** Returns the current process-wide playback device state. */
	public static function deviceState():DeviceState {
		var result = NativeKitAudio.nk_audio_device_get_state();
		AudioResult.check(result.status, "audio.device.state");
		return result.out_state;
	}

	/** Opt-in callback timing; no callback logging or allocations. */
	public static function setDiagnosticsEnabled(enabled:Bool):Void
		AudioResult.check(NativeKitAudio.nk_audio_set_diagnostics_enabled(enabled), "audio.diagnostics.enable");

	/** Cumulative independent atomic samples for the current engine lifetime. */
	public static function diagnostics():AudioDiagnostics {
		var value = new NativeAudioDiagnostics();
		value.struct_size = NativeAudioDiagnostics.byteSize();
		var result = NativeKitAudio.nk_audio_get_diagnostics(value);
		AudioResult.check(result.status, "audio.diagnostics.read");
		return new AudioDiagnostics(result.out_diagnostics);
	}

	/** Returns the monotonic process-wide playback-device clock in PCM frames. */
	public static function timeFrames():Int64 {
		var result = NativeKitAudio.nk_audio_get_time_pcm_frames();
		AudioResult.check(result.status, "audio.mixer.timeFrames");
		return result.out_time_pcm_frames;
	}

	/** Returns the process-wide audio engine sample rate in frames per second. */
	public static function sampleRate():Int {
		var result = NativeKitAudio.nk_audio_get_sample_rate();
		AudioResult.check(result.status, "audio.mixer.sampleRate");
		return result.out_sample_rate;
	}

	/** Returns the process-wide audio engine interleaved output channel count. */
	public static function channels():Int {
		var result = NativeKitAudio.nk_audio_get_channels();
		AudioResult.check(result.status, "audio.mixer.channels");
		return result.out_channels;
	}

	/** Sets the master output's linear gain. */
	public static function setMasterVolume(volume:Float):Void
		AudioResult.check(NativeKitAudio.nk_audio_set_master_volume(volume),
			"audio.mixer.setMasterVolume");

	/** The master output's linear gain. */
	public static function masterVolume():Float {
		var result = NativeKitAudio.nk_audio_get_master_volume();
		AudioResult.check(result.status, "audio.mixer.masterVolume");
		return result.out_volume;
	}

	/** Sets the process-wide listener position in world coordinates. */
	public static function setListenerPosition(position:Vector3):Void {
		if (position == null)
			throw BindingError.invalidArgument("Mixer.setListenerPosition", "Audio listener position must not be null");
		AudioResult.check(NativeKitAudio.nk_audio_listener_set_position(position.nativeValue()),
			"audio.listener.setPosition");
	}

	/** Returns the process-wide listener position in world coordinates. */
	public static function listenerPosition():Vector3 {
		var result = NativeKitAudio.nk_audio_listener_get_position();
		AudioResult.check(result.status, "audio.listener.position");
		return Vector3.fromNative(result.out_position);
	}

	/** Sets the process-wide listener forward direction. */
	public static function setListenerDirection(direction:Vector3):Void {
		if (direction == null)
			throw BindingError.invalidArgument("Mixer.setListenerDirection",
				"Audio listener direction must not be null");
		AudioResult.check(NativeKitAudio.nk_audio_listener_set_direction(direction.nativeValue()),
			"audio.listener.setDirection");
	}

	/** Returns the process-wide listener forward direction. */
	public static function listenerDirection():Vector3 {
		var result = NativeKitAudio.nk_audio_listener_get_direction();
		AudioResult.check(result.status, "audio.listener.direction");
		return Vector3.fromNative(result.out_direction);
	}

	/** Sets the process-wide listener velocity in world units per second. */
	public static function setListenerVelocity(velocity:Vector3):Void {
		if (velocity == null)
			throw BindingError.invalidArgument("Mixer.setListenerVelocity", "Audio listener velocity must not be null");
		AudioResult.check(NativeKitAudio.nk_audio_listener_set_velocity(velocity.nativeValue()),
			"audio.listener.setVelocity");
	}

	/** Returns the process-wide listener velocity in world units per second. */
	public static function listenerVelocity():Vector3 {
		var result = NativeKitAudio.nk_audio_listener_get_velocity();
		AudioResult.check(result.status, "audio.listener.velocity");
		return Vector3.fromNative(result.out_velocity);
	}

	/** Sets the process-wide listener world-up direction. */
	public static function setListenerWorldUp(worldUp:Vector3):Void {
		if (worldUp == null)
			throw BindingError.invalidArgument("Mixer.setListenerWorldUp", "Audio listener world up must not be null");
		AudioResult.check(NativeKitAudio.nk_audio_listener_set_world_up(worldUp.nativeValue()),
			"audio.listener.setWorldUp");
	}

	/** Returns the process-wide listener world-up direction. */
	public static function listenerWorldUp():Vector3 {
		var result = NativeKitAudio.nk_audio_listener_get_world_up();
		AudioResult.check(result.status, "audio.listener.worldUp");
		return Vector3.fromNative(result.out_world_up);
	}

	/** Sets the process-wide listener directional attenuation cone. */
	public static function setListenerCone(cone:Cone):Void {
		if (cone == null)
			throw BindingError.invalidArgument("Mixer.setListenerCone", "Audio listener cone must not be null");
		AudioResult.check(NativeKitAudio.nk_audio_listener_set_cone(cone.innerAngleRadians,
			cone.outerAngleRadians, cone.outerGain), "audio.listener.setCone");
	}

	/** Returns the process-wide listener directional attenuation cone. */
	public static function listenerCone():Cone {
		var result = NativeKitAudio.nk_audio_listener_get_cone();
		AudioResult.check(result.status, "audio.listener.cone");
		return new Cone(result.out_inner_angle_radians, result.out_outer_angle_radians,
			result.out_outer_gain);
	}

	/** Sets the speed of sound used for Doppler calculations. */
	public static function setSpeedOfSound(speed:Float):Void
		AudioResult.check(NativeKitAudio.nk_audio_listener_set_speed_of_sound(speed),
			"audio.listener.setSpeedOfSound");

	/** Returns the speed of sound used for Doppler calculations. */
	public static function speedOfSound():Float {
		var result = NativeKitAudio.nk_audio_listener_get_speed_of_sound();
		AudioResult.check(result.status, "audio.listener.speedOfSound");
		return result.out_speed;
	}
}
