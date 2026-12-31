package haxeon.canvas;

import nativekit.ffi.NativeKitCanvas;
import nativekit.ffi.NativeKitCanvas.nkcanvas_resource;
import std.bytes.Bytes;

/** An immutable image resource uploaded to the UI renderer. */
class Image extends CanvasResource {
	static var nextIdentity:Int = 1;

	/** Stable process-local identity used by value caches and diagnostics. */
	public final identity:Int;

	/** Its width, in pixels. */
	public final width:Int;

	/** Its height, in pixels. */
	public final height:Int;

	/** How its pixels are stored. */
	public final format:ImageFormat;

	/** How it is sampled when drawn larger or smaller. */
	public final filter:ImageFilter;

	private function new(value:nkcanvas_resource, width:Int, height:Int, format:ImageFormat,
			filter:ImageFilter) {
		super(value);
		identity = nextIdentity++;
		this.width = width;
		this.height = height;
		this.format = format;
		this.filter = filter;
	}

	/** An image of `pixels`, uploaded to the renderer. Throws when the pixels do not match the size and format. */
	public static function create(width:Int, height:Int, format:ImageFormat, pixels:Bytes,
			filter:ImageFilter = ImageFilter.Linear):Image {
		if (width <= 0 || height <= 0)
			throw Exception("Image dimensions must be positive");
		var bytesPerPixel = format == ImageFormat.R8 ? 1 : format == ImageFormat.Rgba8 ? 4 : 0;
		if (bytesPerPixel == 0 || pixels == null || pixels.length != width * height * bytesPerPixel)
			throw Exception("Image pixel data does not match its dimensions and format");
		var made = NativeKitCanvas.nkcanvas_image_create_filtered(width, height, format, pixels,
			filter);
		CanvasResult.check(made.status, "image.create");
		return Image(made.out_image, width, height, format, filter);
	}

	/**
	 * An RGBA8 image whose pixels the embedding web page holds in `Module.nkImageSources[source]`, uploaded without a copy
	 * through the program; see `refresh`. Web only: throws elsewhere.
	 */
	public static function webSource(width:Int, height:Int, source:Int):Image {
		var made = NativeKitCanvas.nkcanvas_image_create_web_source(width, height, source);
		CanvasResult.check(made.status, "image.webSource");
		return Image(made.out_image, width, height, ImageFormat.Rgba8, ImageFilter.Linear);
	}

	/** Uploads a `webSource` image's source again when it is next drawn. */
	public function refresh():Void
		CanvasResult.check(NativeKitCanvas.nkcanvas_image_invalidate(nativeHandle()), "image.refresh");

	/** Synchronously decodes an image file. Use an application worker for blocking I/O. */
	public static function loadFile(path:String,
			filter:ImageFilter = ImageFilter.Linear):Image {
		if (path == null || path.isEmpty())
			throw Exception("Image path must not be empty");
		var made = NativeKitCanvas.nkcanvas_image_load_file(path, filter);
		CanvasResult.check(made.status, "image.loadFile");
		return Image(made.out_image, made.out_width, made.out_height,
			ImageFormat.Rgba8, filter);
	}

	/** Synchronously decodes encoded image bytes in memory as RGBA8. */
	public static function loadBytes(data:Bytes,
			filter:ImageFilter = ImageFilter.Linear):Image {
		if (data == null || data.length == 0)
			throw Exception("Image data must not be empty");
		var made = NativeKitCanvas.nkcanvas_image_load_memory(data, filter);
		CanvasResult.check(made.status, "image.loadBytes");
		return Image(made.out_image, made.out_width, made.out_height,
			ImageFormat.Rgba8, filter);
	}
}

/** Texture sampling used when an image is drawn larger or smaller than its source. */
typedef ImageFilter = NativeKitCanvas.CanvasImageFilter;

/** Pixel formats accepted by Image.create. */
typedef ImageFormat = NativeKitCanvas.CanvasImageFormat;
