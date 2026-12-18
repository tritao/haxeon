package haxeon.canvas;

import nativekit.ffi.NativeKitCanvas;

/**
 * A surface that draws a coloured triangle mesh in 3D, with a depth test, through a perspective camera: a small model
 * shown in a canvas without a GPU renderer of the application's own. Draw it with `Canvas.drawSurface`.
 */
class MeshSurface extends GraphicsSurface {
	/**
	 * A mesh of `positions` (x, y and z for each vertex), `colors` (one 0xRRGGBBAA straight color for each vertex) and
	 * `indices` (three vertices for each triangle). The arrays are copied. The camera starts at the origin looking down -z.
	 */
	public static function create(positions:Array<Float>, colors:Array<Int>, indices:Array<Int>):MeshSurface {
		var made = NativeKitCanvas.nkcanvas_mesh_surface_create(positions, colors, indices);
		CanvasResult.check(made.status, "meshSurface.create");
		return new MeshSurface(made.out_surface);
	}

	/**
	 * Places the camera: `modelView` is a column-major 4x4 matrix (16 values), and the projection a perspective one with
	 * `verticalFieldOfView` radians between `nearPlane` and `farPlane`, fitted to the size the surface is drawn at. The
	 * surface draws again only when the view changes.
	 */
	public function setView(modelView:Array<Float>, verticalFieldOfView:Float, nearPlane:Float, farPlane:Float):Void {
		if (isDisposed())
			throw new Exception("meshSurface.setView requires a live surface");
		CanvasResult.check(NativeKitCanvas.nkcanvas_mesh_surface_set_view(nativeHandle(), modelView,
			verticalFieldOfView, nearPlane,
			farPlane), "meshSurface.setView");
	}
}
