package haxeon.platform.system;

import std.bytes.Bytes;

/** Tightly packed RGBA8 pixel image read from or written to the system clipboard. */
class ClipboardImage {
	/** Image width in pixels. */
	public final width:Int;

	/** Image height in pixels. */
	public final height:Int;

	/** Tightly packed row-major RGBA8 pixels (`width * height * 4` bytes). */
	public final pixels:Bytes;

	/** Creates a clipboard image value around tightly packed RGBA8 pixels. */
	public function new(width:Int, height:Int, pixels:Bytes) {
		this.width = width;
		this.height = height;
		this.pixels = pixels;
	}
}
