package compiler.core;

import std.bytes.Bytes;
import std.bytes.SegmentedBytes;

/** Writes bytes held in segments to a stream, such as a file `DiskFiles.open` opened, without joining them first. */
class SegmentedOutput {
	static inline final WRITE_BUFFER_SIZE = 65536;

	@:processWide("per-thread 64 KiB coalescing buffer for SegmentedOutput.writeStream")
	static final threadBuffer = new std.thread.ThreadLocal<Null<Bytes>>();

	/** Releases the calling thread's coalescing write buffer. */
	public static function releaseThreadScratch():Void
		threadBuffer.value = null;

	/** Writes everything `segments` holds to `output`, in order, coalescing small segments to cut write syscalls. */
	public static function writeStream(segments:SegmentedBytes, output:std.io.Writer):Void {
		var count = segments.segmentCount;
		if (count == 0)
			return;
		if (count == 1) {
			var length = segments.segmentLength(0);
			if (length > 0)
				DiskFiles.written(output.write(segments.segmentBytes(0), 0, length));
			return;
		}
		var total = segments.length;
		if (total == 0)
			return;
		var buffer = threadBuffer.value;
		if (buffer != null)
			threadBuffer.value = null;
		else
			buffer = Bytes.alloc(WRITE_BUFFER_SIZE);
		defer threadBuffer.value = buffer;
		var capacity = buffer.length;
		var used = 0;
		for (index in 0...count) {
			var length = segments.segmentLength(index);
			if (length == 0)
				continue;
			var chunk = segments.segmentBytes(index);
			if (length >= capacity) {
				if (used > 0) {
					DiskFiles.written(output.write(buffer, 0, used));
					used = 0;
				}
				DiskFiles.written(output.write(chunk, 0, length));
				continue;
			}
			if (used + length > capacity) {
				DiskFiles.written(output.write(buffer, 0, used));
				used = 0;
			}
			buffer.blit(used, chunk, 0, length);
			used += length;
		}
		if (used > 0)
			DiskFiles.written(output.write(buffer, 0, used));
	}
}
