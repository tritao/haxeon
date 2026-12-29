package haxeon.image;

import haxeon.image.ImageTypes.ImageFormat;
import haxeon.image.ImageTypes.PixelFormat;
import haxeon.image.ImageTypes.ResizeFilter;
import haxeon.platform.NativeKitError;
import std.bytes.Bytes;

/** Tightly packed CPU pixel buffer produced by decoding or resizing an image. */
class RasterImage {
	/** Image width in pixels. */
	public final width:Int;

	/** Image height in pixels. */
	public final height:Int;

	/** Pixel channel layout of `pixels`. */
	public final pixelFormat:PixelFormat;

	/** Tightly packed row-major pixels (`width * height * bytesPerPixel`). */
	public final pixels:Bytes;

	/** Container format the image was decoded from, or `Unknown` when constructed directly. */
	public final sourceFormat:ImageFormat;

	/** Native channel count of the source image, or output channels when constructed directly. */
	public final sourceChannels:Int;

	/** Creates a CPU raster image around a pixel buffer. */
	public function new(width:Int, height:Int, pixelFormat:PixelFormat, pixels:Bytes,
			?sourceFormat:ImageFormat, sourceChannels:Int = 0) {
		this.width = width;
		this.height = height;
		this.pixelFormat = pixelFormat;
		this.pixels = pixels;
		this.sourceFormat = sourceFormat ?? ImageFormat.Unknown;
		this.sourceChannels = sourceChannels > 0 ? sourceChannels : Images.bytesPerPixel(pixelFormat);
	}

	/** Resizes this image to `(targetWidth, targetHeight)` using `filter`. */
	public function resize(targetWidth:Int, targetHeight:Int,
			?filter:ResizeFilter):Result<RasterImage, NativeKitError>
		return Images.resize(pixels, width, height, targetWidth, targetHeight, pixelFormat, filter);

	/** Encodes this image as PNG bytes. */
	public function encodePng():Result<Bytes, NativeKitError>
		return Images.encodePng(pixels, width, height, pixelFormat);

	/** Encodes this image as JPEG bytes with `quality` in `1..100` (`0` uses default 85). */
	public function encodeJpeg(quality:Int = 0):Result<Bytes, NativeKitError>
		return Images.encodeJpeg(pixels, width, height, pixelFormat, quality);
}
