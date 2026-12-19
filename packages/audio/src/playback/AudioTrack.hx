package haxeon.audio.playback;

import haxeon.audio.Clip;
import haxeon.audio.Voice;
import haxeon.audio.VoiceOptions;
import haxeon.platform.BindingError;

/**
 * Borrowed source descriptor for long-running playback.
 *
 * A track owns no native resources. Its clip must remain alive until every
 * player using the track has been disposed.
 */
class AudioTrack {
	/** The clip it plays. */
	public final clip:Clip;

	/** The gain it plays at. */
	public final volume:Float;

	/** Its pitch multiplier. */
	public final pitch:Float;

	/** Its voice priority on its bus. */
	public final priority:Int;
	final voiceOptions:VoiceOptions;

	/** A track of `clip`, with `options` or the defaults. */
	public function new(clip:Clip, ?options:AudioTrackOptions) {
		if (clip == null)
			throw BindingError.invalidArgument("AudioTrack.new", "Audio track clip must not be null");
		if (clip.isDisposed())
			throw BindingError.invalidArgument("AudioTrack.new", "Audio track clip must be live");
		if (options == null)
			options = new AudioTrackOptions();
		if (!finite(options.volume) || options.volume < 0.0)
			throw BindingError.invalidArgument("AudioTrack.new", "Audio track volume must be finite and non-negative");
		if (!finite(options.pitch) || options.pitch <= 0.0)
			throw BindingError.invalidArgument("AudioTrack.new", "Audio track pitch must be finite and positive");
		if (options.priority < 0)
			throw BindingError.invalidArgument("AudioTrack.new", "Audio track priority must be non-negative");
		this.clip = clip;
		this.volume = options.volume;
		this.pitch = options.pitch;
		this.priority = options.priority;
		this.voiceOptions = copyVoiceOptions(options.voiceOptions);
	}

	/** Returns whether this track creates looping voices. */
	public function isLooping():Bool
		return voiceOptions.looping;

	/** Creates a stopped voice configured for this track. */
	@:allow(haxeon.audio.playback.AudioTrackPlayer)
	function createVoice():Voice
		return clip.createVoice(voiceOptions);

	static function copyVoiceOptions(source:VoiceOptions):VoiceOptions {
		var result = new VoiceOptions();
		if (source != null) {
			result.looping = source.looping;
			result.streaming = source.streaming;
			result.asynchronous = source.asynchronous;
		}
		return result;
	}

	static inline function finite(value:Float):Bool
		return value == value && value - value == 0.0;
}
