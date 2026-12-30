package compiler.core;

import std.bytes.SegmentedBytes;

/** Writes bytes held in segments to a stream, such as a file `DiskFiles.open` opened, without joining them first. */
class SegmentedOutput {
	/** Writes everything `segments` holds to `output`, in order. */
	public static function writeStream(segments:SegmentedBytes, output:std.io.Writer):Void {
		for (index in 0...segments.segmentCount)
			DiskFiles.written(output.write(segments.segmentBytes(index), 0, segments.segmentLength(index)));
	}
}
