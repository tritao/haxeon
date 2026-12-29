package compiler.core;

import std.bytes.SegmentedBytes;

/** Writes bytes held in segments to a `haxe.io.Output`, such as a file `sys.io.File.write` opened, without joining them first. */
class SegmentedOutput {
	/** Writes everything `segments` holds to `output`, in order. */
	public static function write(segments:SegmentedBytes, output:haxe.io.Output):Void {
		for (index in 0...segments.segmentCount)
			output.writeFullBytes(segments.segmentBytes(index), 0, segments.segmentLength(index));
	}

	/** Writes everything `segments` holds to the std stream `output`, in order. */
	public static function writeStream(segments:SegmentedBytes, output:std.io.Writer):Void {
		for (index in 0...segments.segmentCount)
			DiskFiles.written(output.write(segments.segmentBytes(index), 0, segments.segmentLength(index)));
	}
}
