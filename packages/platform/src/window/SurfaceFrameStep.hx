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

	/**
	 * Executes this frame step synchronously on the current thread without a window surface, then marks it consumed.
	 * Intended for headless offscreen hosts sharing a headless NativeKit GPU renderer.
	 */
	public function runHeadless():Void {
		if (consumed)
			throw BindingError.invalidState("SurfaceFrameStep", "Frame step was already consumed");
		consumed = true;
		NativeKitWindow.nk_surface_frame_step_run_headless_checked(handle);
	}

	public function dispose():Void {
		if (consumed)
			return;
		NativeKitWindow.nk_surface_frame_step_destroy_checked(handle);
		consumed = true;
	}
}
