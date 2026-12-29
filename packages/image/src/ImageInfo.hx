package haxeon.image;

import haxeon.image.ImageTypes.ImageFormat;
import nativekit.ffi.NativeKitImageTypes.ImageInfoRecord;

/** Metadata reported by image probe, decode, and thumbnail operations. */
class ImageInfo {
	/** Detected encoded container format. */
	public final format:ImageFormat;

	/** Image width in pixels. */
	public final width:Int;

	/** Image height in pixels. */
	public final height:Int;

	/** Native channel count reported by the source header (or output channels for thumbnails). */
	public final channels:Int;

	/** Creates an image metadata record. */
	public function new(format:ImageFormat, width:Int, height:Int, channels:Int) {
		this.format = format;
		this.width = width;
		this.height = height;
		this.channels = channels;
	}

	internal static function fromNative(record:ImageInfoRecord):ImageInfo
		return ImageInfo(record.format, record.width, record.height, record.channels);
}
