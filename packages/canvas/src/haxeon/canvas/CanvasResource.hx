package haxeon.canvas;

import nativekit.ffi.NativeKitCanvas;

/** Common lifetime implementation for typed UI resources. */
class CanvasResource implements Disposable {
	var value:nkcanvas_resource;
	var disposed:Bool;

	function new(value:nkcanvas_resource) {
		this.value = value;
		disposed = false;
	}

	/** Releases this resource. Repeated disposal is safe. */
	public function dispose():Void {
		if (disposed)
			return;
		var status = NativeKitCanvas.nkcanvas_resource_destroy(value);
		disposed = true;
		CanvasResult.check(status, "resource.dispose");
	}

	/** Whether it was disposed, after which it may not be used. */
	public function isDisposed():Bool
		return disposed;

	@:allow(haxeon.canvas.CanvasCommandBuffer)
	@:allow(haxeon.canvas.Canvas)
	@:allow(haxeon.canvas.DisplayList)
	@:allow(haxeon.canvas.FontCollection)
	@:allow(haxeon.canvas.GraphicsSurface)
	@:allow(ShowcaseCube)
	@:allow(haxeon.canvas.TextLayout)
	@:allow(haxeon.ui.LayoutSession)
	private function nativeHandle():nkcanvas_resource {
		if (disposed)
			throw new Exception("NativeKit UI resource has been disposed");
		return value;
	}
}
