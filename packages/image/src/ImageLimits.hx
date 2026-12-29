package haxeon.image;

import nativekit.ffi.NativeKitImageTypes.ImageLimitsRecord;
import std.Int64;

/**
 * Resource bounds enforced before pixel allocation. Any zero field uses NativeKit's corresponding
 * default ceiling (64 MiB encoded input, 16384 pixels per side, 64 megapixels total).
 */
class ImageLimits {
	/** Maximum encoded input size in bytes, or `0` for the default ceiling. */
	public final maxInputBytes:Int;

	/** Maximum image width in pixels, or `0` for the default ceiling. */
	public final maxWidth:Int;

	/** Maximum image height in pixels, or `0` for the default ceiling. */
	public final maxHeight:Int;

	/** Maximum total pixel count (`width * height`), or `0` for the default ceiling. */
	public final maxPixels:Int64;

	/** Creates explicit resource bounds; omit or pass `0` for any limit that should use the default. */
	public function new(maxInputBytes:Int = 0, maxWidth:Int = 0, maxHeight:Int = 0,
			?maxPixels:Int64) {
		this.maxInputBytes = maxInputBytes;
		this.maxWidth = maxWidth;
		this.maxHeight = maxHeight;
		this.maxPixels = maxPixels ?? Int64.ofInt(0);
	}

	internal function toNative():ImageLimitsRecord {
		var record = ImageLimitsRecord();
		record.max_input_bytes = maxInputBytes;
		record.max_width = maxWidth;
		record.max_height = maxHeight;
		record.max_pixels = maxPixels;
		return record;
	}
}
