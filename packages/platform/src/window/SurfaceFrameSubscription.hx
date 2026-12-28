package haxeon.platform.window;

import haxeon.platform.window.Surface;
import nativekit.ffi.NativeKitWindowTypes.SurfaceFrameCallbackCallback;

/** Registration token for one retained NativeKit frame callback. */
class SurfaceFrameSubscription implements Disposable {
	var disposed:Bool = false;

	@:allow(haxeon.platform.window.Surface)
	private function new(final surface:Surface, final callback:SurfaceFrameCallbackCallback) {}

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
