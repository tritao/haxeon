package haxeon.canvas;

import haxeon.platform.interop.GraphicsImageRef;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitCanvas;
import nativekit.ffi.NativeKitTypes;

/** Typed compositable surface produced by NativeKit's renderer. */
class GraphicsSurface extends CanvasResource {
	private function new(value:nkcanvas_resource)
		super(value);

	/** Imports a sampled image/target produced by Graphics. */
	public static function fromGraphicsImage(image:GraphicsImage):GraphicsSurface {
		return fromHandle(image);
	}

	/** Imports a retained backend-neutral image produced by Graphics. */
	public static function fromImage(image:GraphicsImageRef):GraphicsSurface {
		if (image == null)
			throw new Exception("graphicsSurface.fromImage requires an image");
		return fromHandle(image.nativeHandle());
	}

	static function fromHandle(image:GraphicsImage):GraphicsSurface {
		var made = NativeKitCanvas.nkcanvas_graphics_surface_create(image);
		CanvasResult.check(made.status, "graphicsSurface.fromGraphicsImage");
		return new GraphicsSurface(made.out_surface);
	}
}
