import haxeon.audio.AudioEvent;
import haxeon.audio.AudioEventDecoder;
import haxeon.platform.NativeKitError;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.Result;
import std.test.Expect;

function handle(id:Int):Handle
	return new Handle(id);

function isUnknown(error:NativeKitError):Bool
	return switch error {
		case Failed(code, _): code == Result.ErrorUnknown.rawValue;
		case _: false;
	};

@:test function audioEventDecoderDecodesAllAudioEvents():Void {
	var zero:Int64 = 0;

	Expect.equal(switch AudioEventDecoder.decodeFields(EventKind.AudioVoiceComplete, handle(16), zero, Result.Ok) {
		case VoiceComplete(source): source.rawValue == 16;
		case _: false;
	}, true);

	Expect.equal(switch [
		AudioEventDecoder.decodeFields(EventKind.AudioVoiceStolen, handle(21), zero, Result.Ok),
		AudioEventDecoder.decodeFields(EventKind.AudioVoiceVirtualized, handle(22), zero, Result.Ok),
		AudioEventDecoder.decodeFields(EventKind.AudioVoiceResumed, handle(23), zero, Result.Ok)
	] {
		case [VoiceStolen(stolen), VoiceVirtualized(virtualized), VoiceResumed(resumed)]:
			stolen.rawValue == 21 && virtualized.rawValue == 22 && resumed.rawValue == 23;
		case _: false;
	}, true);

	Expect.equal(switch AudioEventDecoder.decodeFields(EventKind.AudioVoiceReady, handle(17), zero, Result.Ok) {
		case VoiceReady(source): source.rawValue == 17;
		case _: false;
	}, true);

	Expect.equal(switch AudioEventDecoder.decodeFields(EventKind.AudioVoiceLoadFailed, handle(18), zero,
		Result.ErrorUnknown) {
			case VoiceLoadFailed(source, error): source.rawValue == 18 && isUnknown(error);
			case _: false;
		}, true);

	Expect.equal(switch AudioEventDecoder.decodeFields(EventKind.AudioClipReady, handle(19), 19, Result.Ok) {
		case ClipReady(source, request): source.rawValue == 19 && '$request' == "19";
		case _: false;
	}, true);

	Expect.equal(switch AudioEventDecoder.decodeFields(EventKind.AudioClipLoadFailed, handle(20), 20,
		Result.ErrorUnknown) {
			case ClipLoadFailed(source, request, error):
				source.rawValue == 20 && '$request' == "20" && isUnknown(error);
			case _: false;
		}, true);

	Expect.equal(switch AudioEventDecoder.decodeFields(EventKind.AudioVoiceStreamFailed, handle(24), zero,
		Result.ErrorUnknown) {
			case VoiceStreamFailed(source, error): source.rawValue == 24 && isUnknown(error);
			case _: false;
		}, true);

	Expect.equal(switch [
		AudioEventDecoder.decodeFields(EventKind.AudioDeviceStarted, handle(0), zero, Result.Ok),
		AudioEventDecoder.decodeFields(EventKind.AudioDeviceStopped, handle(0), zero, Result.Ok),
		AudioEventDecoder.decodeFields(EventKind.AudioDeviceRerouted, handle(0), zero, Result.Ok),
		AudioEventDecoder.decodeFields(EventKind.AudioDeviceInterruptionBegan, handle(0), zero, Result.Ok),
		AudioEventDecoder.decodeFields(EventKind.AudioDeviceInterruptionEnded, handle(0), zero, Result.Ok)
	] {
		case [
			DeviceStarted,
			DeviceStopped,
			DeviceRerouted,
			DeviceInterruptionBegan,
			DeviceInterruptionEnded
		]: true;
		case _: false;
	}, true);

	Expect.equal(AudioEventDecoder.decodeFields(EventKind.WindowClose, handle(1), zero, Result.Ok) == null, true);
}
