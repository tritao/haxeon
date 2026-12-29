package haxeon.image;

import haxeon.image.ImageTypes.ImageFormat;
import haxeon.image.ImageTypes.PixelFormat;
import haxeon.image.ImageTypes.ResizeFilter;
import haxeon.platform.BindingError;
import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import nativekit.ffi.NativeKitImage;
import nativekit.ffi.NativeKitImageTypes.ImageLimitsRecord;
import std.bytes.Bytes;

/**
 * Bounded CPU raster image probe, decode, resize, thumbnail, and PNG/JPEG encode operations backed
 * by NativeKit's optional `image` module. Requires no window or GPU context.
 */
class Images {
	/** Returns the packed byte stride of one pixel in `format`. */
	public static function bytesPerPixel(format:PixelFormat):Int
		return switch format {
			case PixelFormat.Rgba8: 4;
			case PixelFormat.Rgb8: 3;
			case PixelFormat.Gray8: 1;
		};

	/** Inspects encoded image bytes without decoding pixels. */
	public static function probeBytes(data:Bytes,
			?limits:ImageLimits):Result<ImageInfo, NativeKitError> {
		if (data.length == 0)
			throw BindingError.invalidArgument("image.probeBytes", "Encoded image data must not be empty");
		var nativeLimits = toNativeLimits(limits);
		var result = NativeKitImage.nk_image_probe_memory(data, nativeLimits);
		return NativeKitStatus.made(result.status, "image.probeBytes",
			NativeKitImage.nk_image_last_error(), () -> ImageInfo.fromNative(result.out_info));
	}

	/** Inspects an encoded image file without decoding pixels. */
	public static function probeFile(path:String,
			?limits:ImageLimits):Result<ImageInfo, NativeKitError> {
		if (path.isEmpty())
			throw BindingError.invalidArgument("image.probeFile", "Image path must not be empty");
		var nativeLimits = toNativeLimits(limits);
		var result = NativeKitImage.nk_image_probe_file(path, nativeLimits);
		return NativeKitStatus.made(result.status, "image.probeFile",
			NativeKitImage.nk_image_last_error(), () -> ImageInfo.fromNative(result.out_info));
	}

	/** Decodes encoded image bytes into tightly packed pixels of `pixelFormat` (defaults to `Rgba8`). */
	public static function decodeBytes(data:Bytes, ?pixelFormat:PixelFormat,
			?limits:ImageLimits):Result<RasterImage, NativeKitError> {
		if (data.length == 0)
			throw BindingError.invalidArgument("image.decodeBytes", "Encoded image data must not be empty");
		var format = pixelFormat ?? PixelFormat.Rgba8;
		var nativeLimits = toNativeLimits(limits);
		var result = NativeKitImage.nk_image_decode_memory(data, format, nativeLimits);
		return NativeKitStatus.made(result.status, "image.decodeBytes",
			NativeKitImage.nk_image_last_error(), () -> {
				var info = result.out_info;
				RasterImage(info.width, info.height, format, result.out_pixels, info.format,
					info.channels);
			});
	}

	/** Decodes an encoded image file into tightly packed pixels of `pixelFormat` (defaults to `Rgba8`). */
	public static function decodeFile(path:String, ?pixelFormat:PixelFormat,
			?limits:ImageLimits):Result<RasterImage, NativeKitError> {
		if (path.isEmpty())
			throw BindingError.invalidArgument("image.decodeFile", "Image path must not be empty");
		var format = pixelFormat ?? PixelFormat.Rgba8;
		var nativeLimits = toNativeLimits(limits);
		var result = NativeKitImage.nk_image_decode_file(path, format, nativeLimits);
		return NativeKitStatus.made(result.status, "image.decodeFile",
			NativeKitImage.nk_image_last_error(), () -> {
				var info = result.out_info;
				RasterImage(info.width, info.height, format, result.out_pixels, info.format,
					info.channels);
			});
	}

	/**
	 * Decodes encoded image bytes and fits them inside `(maxWidth, maxHeight)` while preserving
	 * aspect ratio without upscaling images that already fit.
	 */
	public static function thumbnailBytes(data:Bytes, maxWidth:Int, maxHeight:Int,
			?pixelFormat:PixelFormat, ?filter:ResizeFilter,
			?limits:ImageLimits):Result<RasterImage, NativeKitError> {
		if (data.length == 0)
			throw BindingError.invalidArgument("image.thumbnailBytes", "Encoded image data must not be empty");
		var format = pixelFormat ?? PixelFormat.Rgba8;
		var chosenFilter = filter ?? ResizeFilter.Default;
		var nativeLimits = toNativeLimits(limits);
		var result = NativeKitImage.nk_image_thumbnail_memory(data, maxWidth, maxHeight, format,
			chosenFilter, nativeLimits);
		return NativeKitStatus.made(result.status, "image.thumbnailBytes",
			NativeKitImage.nk_image_last_error(), () -> {
				var info = result.out_info;
				RasterImage(info.width, info.height, format, result.out_pixels, info.format,
					info.channels);
			});
	}

	/** Resizes tightly packed pixels from `(srcWidth, srcHeight)` to `(dstWidth, dstHeight)`. */
	public static function resize(pixels:Bytes, srcWidth:Int, srcHeight:Int, dstWidth:Int,
			dstHeight:Int, ?pixelFormat:PixelFormat,
			?filter:ResizeFilter):Result<RasterImage, NativeKitError> {
		var format = pixelFormat ?? PixelFormat.Rgba8;
		var chosenFilter = filter ?? ResizeFilter.Default;
		var result = NativeKitImage.nk_image_resize(pixels, srcWidth, srcHeight, format, dstWidth,
			dstHeight, chosenFilter);
		return NativeKitStatus.made(result.status, "image.resize",
			NativeKitImage.nk_image_last_error(), () ->
				RasterImage(dstWidth, dstHeight, format, result.out_pixels, ImageFormat.Unknown,
					bytesPerPixel(format)));
	}

	/** Encodes tightly packed pixels as PNG bytes. */
	public static function encodePng(pixels:Bytes, width:Int, height:Int,
			?pixelFormat:PixelFormat):Result<Bytes, NativeKitError> {
		var format = pixelFormat ?? PixelFormat.Rgba8;
		var result = NativeKitImage.nk_image_encode_png(pixels, width, height, format);
		return NativeKitStatus.made(result.status, "image.encodePng",
			NativeKitImage.nk_image_last_error(), () -> result.out_bytes);
	}

	/** Encodes tightly packed pixels as JPEG bytes (`quality` 1..100; `0` uses default 85). */
	public static function encodeJpeg(pixels:Bytes, width:Int, height:Int, ?pixelFormat:PixelFormat,
			quality:Int = 0):Result<Bytes, NativeKitError> {
		var format = pixelFormat ?? PixelFormat.Rgba8;
		var result = NativeKitImage.nk_image_encode_jpeg(pixels, width, height, format, quality);
		return NativeKitStatus.made(result.status, "image.encodeJpeg",
			NativeKitImage.nk_image_last_error(), () -> result.out_bytes);
	}

	static function toNativeLimits(limits:Null<ImageLimits>):Null<ImageLimitsRecord>
		return limits?.toNative();
}
