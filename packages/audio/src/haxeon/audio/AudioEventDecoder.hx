package haxeon.audio;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKitTypes.Event;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.Result;

/** Decodes lifecycle, completion, concurrency, and device events emitted by the audio module. */
internal class AudioEventDecoder {
	public static function decode(event:Event):Null<AudioEvent>
		return decodeFields(event.get_kind(), event.get_source(), event.get_request_id(), event.get_result());

	public static function decodeFields(kind:EventKind, source:Handle, request:Int64,
			result:Result):Null<AudioEvent>
		return switch kind {
			case EventKind.AudioClipReady: ClipReady(source, request);
			case EventKind.AudioClipLoadFailed: ClipLoadFailed(source, request, failure(result));
			case EventKind.AudioVoiceReady: VoiceReady(source);
			case EventKind.AudioVoiceLoadFailed: VoiceLoadFailed(source, failure(result));
			case EventKind.AudioVoiceComplete: VoiceComplete(source);
			case EventKind.AudioVoiceStolen: VoiceStolen(source);
			case EventKind.AudioVoiceVirtualized: VoiceVirtualized(source);
			case EventKind.AudioVoiceResumed: VoiceResumed(source);
			case EventKind.AudioVoiceStreamFailed: VoiceStreamFailed(source, failure(result));
			case EventKind.AudioDeviceStarted: DeviceStarted;
			case EventKind.AudioDeviceStopped: DeviceStopped;
			case EventKind.AudioDeviceRerouted: DeviceRerouted;
			case EventKind.AudioDeviceInterruptionBegan: DeviceInterruptionBegan;
			case EventKind.AudioDeviceInterruptionEnded: DeviceInterruptionEnded;
			default: null;
		}

	static function failure(result:Result):NativeKitError
		return NativeKitStatus.reported(result, null);
}
