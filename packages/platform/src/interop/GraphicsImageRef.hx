package haxeon.platform.interop;

import haxeon.platform.BindingError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes.Result;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowTypes.GraphicsApi;
import nativekit.ffi.NativeKitWindowTypes.GraphicsImage;

/** An explicitly retained, backend-neutral sampled graphics image reference. */
class GraphicsImageRef implements Disposable {
	private var disposed:Bool;

	/** Its width, in pixels. */
	public final width:Int;

	/** Its height, in pixels. */
	public final height:Int;

	/** The graphics API it belongs to. */
	public final api:GraphicsApi;

	private function new(private var value:GraphicsImage, width:Int, height:Int, api:GraphicsApi) {
		this.width = width;
		this.height = height;
		this.api = api;
		disposed = false;
	}

	/**
	 * Retains a borrowed core graphics image handle and associates its known
	 * producer metadata: the entry point for a module that produces images, such
	 * as a GPU image or a scene renderer, to hand one to platform consumers.
	 * The returned value owns its reference independently of the original
	 * producer and must be released with dispose(). The caller must supply the
	 * dimensions and API reported by that producer.
	 */
	public static function fromBorrowedHandle(value:GraphicsImage, width:Int, height:Int,
			api:GraphicsApi):GraphicsImageRef {
		if (width <= 0 || height <= 0) {
			throw BindingError.invalidArgument("GraphicsImageRef.fromBorrowedHandle",
				"Graphics image dimensions must be positive");
		}
		NativeKitWindow.nk_graphics_image_retain_checked(value);
		return GraphicsImageRef(value, width, height, api);
	}

	/**
	 * Retains a borrowed image returned across an ID-only module boundary, such as a scene renderer's output, reading its API
	 * from the core. The returned value must be released with dispose().
	 */
	public static function fromBorrowedId(id:Int, width:Int, height:Int):GraphicsImageRef {
		if (id == 0)
			throw BindingError.invalidArgument("GraphicsImageRef.fromBorrowedId", "Graphics image ID must be non-zero");
		var value = GraphicsImage(id);
		var queried = NativeKitWindow.nk_graphics_image_get_info(value);
		if (queried.status != Result.Ok)
			throw NativeKitStatus.failure(queried.status, "GraphicsImageRef.fromBorrowedId", NativeKit.nk_last_error());
		return fromBorrowedHandle(value, width, height, queried.out_info.get_api());
	}

	/** Creates another independently owned reference to this image. */
	public function retain():GraphicsImageRef {
		ensureLive();
		return fromBorrowedHandle(value, width, height, api);
	}

	/** Releases this reference. Repeated disposal is safe. */
	public function dispose():Void {
		if (disposed)
			return;
		NativeKitWindow.nk_graphics_image_release_checked(value);
		disposed = true;
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	/**
	 * Native token for consumers that pass the image to the core, such as a UI surface drawing it; borrowed, valid until this
	 * reference is disposed.
	 */
	public function nativeHandle():GraphicsImage {
		ensureLive();
		return value;
	}

	function ensureLive():Void {
		if (disposed)
			throw BindingError.disposed("GraphicsImageRef.ensureLive", "Graphics image reference has been disposed");
	}
}
