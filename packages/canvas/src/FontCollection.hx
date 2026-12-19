package haxeon.canvas;

/** Collection of fonts used to create text layouts. */
import nativekit.ffi.NativeKitCanvas;
import nativekit.ffi.NativeKitCanvas.nkcanvas_resource;
import std.bytes.Bytes;

/** The fonts text is shaped with, loaded from files and grouped by family. */
class FontCollection extends CanvasResource {
	private function new(value:nkcanvas_resource)
		super(value);

	/** An empty collection. */
	public static function create():FontCollection {
		var made = NativeKitCanvas.nkcanvas_font_collection_create();
		CanvasResult.check(made.status, "fonts.create");
		return new FontCollection(made.out_fonts);
	}

	/** Loads the font file at `path` into the family `family`. */
	public function add(path:String, family:FontFamily = FontFamily.Default):Void
		CanvasResult.check(NativeKitCanvas.nkcanvas_font_collection_add(nativeHandle(), path, family), "fonts.add");

	/** Adds font bytes, which is useful when a browser asset has been fetched into memory. */
	public function addData(name:String, data:Bytes, family:FontFamily = FontFamily.Default):Void
		CanvasResult.check(NativeKitCanvas.nkcanvas_font_collection_add_data(nativeHandle(), name, data,
			family), "fonts.addData");

	/** Adds the bundled browser font or enables platform system-font fallback discovery. */
	public function addDefaultFonts():Void
		CanvasResult.check(NativeKitCanvas.nkcanvas_font_collection_add_default_fonts(nativeHandle()),
			"fonts.addDefaultFonts");
}

/** Font roles used by a FontCollection. */
typedef FontFamily = NativeKitCanvas.CanvasFontFamily;
