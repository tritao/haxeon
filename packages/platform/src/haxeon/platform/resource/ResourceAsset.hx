package haxeon.platform.resource;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.OwnedResourceAssetHandle;
import nativekit.ffi.NativeKitTypes.ResourceAssetHandle;
import nativekit.ffi.NativeKitTypes.ResourceAssetLoadState;
import nativekit.ffi.NativeKitTypes.Result;
import std.bytes.Bytes;

/** One independently owned view of complete bytes retained by a resource cache. */
class ResourceAsset implements Disposable {
	final value:ResourceAssetHandle;
	final owned:OwnedResourceAssetHandle;
	var disposed:Bool = false;

	@:allow(haxeon.platform.resource.ResourceCache)
	private function new(owned:OwnedResourceAssetHandle) {
		this.owned = owned;
		this.value = owned.borrow();
	}

	/** The native asset, for packages that read it. */
	public function nativeHandle():ResourceAssetHandle {
		ensureLive();
		return value;
	}

	/** Returns the URI used as this asset's cache identity. */
	public function uri():String {
		ensureLive();
		var buffer = NativeKit.nk_resource_asset_get_uri_checked(value);
		if (buffer == null)
			throw BindingError.invalidArgument("ResourceAsset.uri", "NativeKit resource asset returned no URI");
		return buffer.sub(0, buffer.length - 1).toString();
	}

	/** Returns the current loading state. */
	public function loadState():ResourceAssetLoadState {
		ensureLive();
		return NativeKit.nk_resource_asset_get_load_state_checked(value);
	}

	/** Why the asset failed to load, or null while it loads and once it is ready. */
	public function loadError():Null<NativeKitError> {
		ensureLive();
		var result = NativeKit.nk_resource_asset_get_result_checked(value);
		return result == Result.Ok ? null : NativeKitStatus.error(result, "resource.asset.load", null);
	}

	/** Returns the complete byte count once the asset is ready. */
	public function size():haxe.Int64 {
		ensureLive();
		return NativeKit.nk_resource_asset_get_size_checked(value);
	}

	/** Returns a copy of the complete bytes; fails while loading or after a load failure. */
	public function copyData():Bytes {
		ensureLive();
		var byteCount = size();
		if (haxe.Int64.compare(byteCount, haxe.Int64.ofInt(0x7fffffff)) > 0)
			throw BindingError.invalidArgument("ResourceAsset.copyData",
				"NativeKit resource asset is too large for a Haxe byte buffer");
		var bytes = Bytes.alloc(haxe.Int64.toInt(byteCount));
		NativeKit.nk_resource_asset_copy_data_checked(value, bytes, byteCount);
		return bytes;
	}

	/** Releases this asset view; the cache entry remains independently retained. */
	public function dispose():Void {
		if (disposed)
			return;
		var status = owned.close();
		disposed = true;
		if (status != null && status != Result.Ok)
			throw NativeKitStatus.failure(status, "resource.asset.dispose", NativeKit.nk_last_error());
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("ResourceAsset.ensureLive", "Resource asset has been disposed");
	}
}
