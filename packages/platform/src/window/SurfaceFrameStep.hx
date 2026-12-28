package haxeon.platform.window;

import haxeon.platform.BindingError;
import nativekit.ffi.NativeKitWindow;
import nativekit.ffi.NativeKitWindowTypes.SurfaceFrameStepHandle;

/** Owns module-prepared frame work until it is submitted or disposed. */
class SurfaceFrameStep implements Disposable {
	final handle:SurfaceFrameStepHandle;
	var consumed = false;

	/**
	 * Takes ownership of `handle`, frame work a module (a GPU batch, a UI renderer) prepared, until SurfaceFrame.submit
	 * consumes it or it is disposed.
	 */
	public function new(handle:SurfaceFrameStepHandle) this.handle = handle;

	@:allow(haxeon.platform.window.SurfaceFrame)
	function nativeHandle():SurfaceFrameStepHandle {
		if (consumed)
			throw BindingError.invalidState("SurfaceFrameStep", "Frame step was already consumed");
		return handle;
	}

	@:allow(haxeon.platform.window.SurfaceFrame)
	function submitted():Void consumed = true;

	public function dispose():Void {
		if (consumed)
			return;
		NativeKitWindow.nk_surface_frame_step_destroy_checked(handle);
		consumed = true;
	}
}
