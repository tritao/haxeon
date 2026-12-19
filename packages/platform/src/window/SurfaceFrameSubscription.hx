package haxeon.platform.window;

import haxeon.platform.window.Surface;
import nativekit.ffi.NativeKitTypes.SurfaceFrameCallbackCallback;

/** Registration token for one retained NativeKit frame callback. */
class SurfaceFrameSubscription implements Disposable {
	final surface:Surface;
	final callback:SurfaceFrameCallbackCallback;
	var disposed:Bool = false;

	@:allow(haxeon.platform.window.Surface)
	private function new(surface:Surface, callback:SurfaceFrameCallbackCallback) {
		this.surface = surface;
		this.callback = callback;
	}

	public function dispose():Void {
		if (disposed)
			return;
		surface.detach(this);
	}

	/** Whether it has been disposed. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.platform.window.Surface)
	function releasedAfterDetach():Void {
		if (disposed)
			return;
		disposed = true;
		callback.close();
	}

}
