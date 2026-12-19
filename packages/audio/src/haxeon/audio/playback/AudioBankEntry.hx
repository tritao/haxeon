package haxeon.audio.playback;

import haxeon.audio.Clip;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;

import haxeon.platform.resource.Resource;
import haxeon.platform.resource.ResourceAsset;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Handle;
import nativekit.ffi.NativeKitTypes.ResourceAssetLoadState;

/**
 * One named resource in an AudioBank.
 *
 * The entry owns its ResourceAsset view. Clips created from it are independent
 * caller-owned audio resources and remain valid after the entry is unloaded.
 */
class AudioBankEntry {
	/** The entry's name in its bank. */
	public final name:String;

	/** The resource it loads. */
	public final resource:Resource;
	final asset:ResourceAsset;

	/** The cache request loading it, which resource events name. */
	public final request:Int64;
	var readyNotified:Bool = false;
	var failedNotified:Bool = false;
	var disposed:Bool = false;

	@:allow(haxeon.audio.playback.AudioBank)
	private function new(name:String, resource:Resource, asset:ResourceAsset, request:Int64) {
		this.name = name;
		this.resource = resource;
		this.asset = asset;
		this.request = request;
	}

	/** Returns the underlying cache asset loading state. */
	public function loadState():ResourceAssetLoadState {
		ensureLive();
		return asset.loadState();
	}

	/** Why the entry failed to load, or null while it loads and once it is ready. */
	public function loadError():Null<NativeKitError> {
		ensureLive();
		return asset.loadError();
	}

	/** Whether it is still loading. */
	public function isLoading():Bool
		return loadState() == ResourceAssetLoadState.Loading;

	/** Whether it has loaded. */
	public function isReady():Bool
		return loadState() == ResourceAssetLoadState.Ready;

	/** Whether loading failed. */
	public function isFailed():Bool
		return loadState() == ResourceAssetLoadState.LoadFailed;

	/** Creates a caller-owned clip from the ready cached bytes, or answers why they do not decode. */
	public function createClip():Result<Clip, NativeKitError> {
		ensureLive();
		if (!isReady())
			throw BindingError.invalidArgument("AudioBankEntry.createClip", "Audio bank entry is not ready: " + name);
		return Clip.fromAsset(asset);
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.audio.playback.AudioBank)
	private function markReadyNotified():Bool {
		if (readyNotified)
			return false;
		readyNotified = true;
		return true;
	}

	@:allow(haxeon.audio.playback.AudioBank)
	private function markFailedNotified():Bool {
		if (failedNotified)
			return false;
		failedNotified = true;
		return true;
	}

	@:allow(haxeon.audio.playback.AudioBank)
	private function matches(source:Handle, eventRequest:Int64):Bool {
		return !disposed && !asset.isDisposed() && asset.nativeHandle().rawValue == source.rawValue
			&& request == eventRequest;
	}

	@:allow(haxeon.audio.playback.AudioBank)
	private function dispose():Void {
		if (disposed)
			return;
		asset.dispose();
		disposed = true;
	}

	function ensureLive():Void {
		if (disposed)
			throw BindingError.invalidArgument("AudioBankEntry.ensureLive",
				"Audio bank entry has been unloaded: " + name);
	}
}
