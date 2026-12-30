import compiler.core.SegmentedOutput;
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.bytes.SegmentedBytes;
import std.io.IoError;
import std.io.Writer;

private class Collected implements Writer {
	public final bytes = new BytesBuffer();

	public function new() {}

	function writeRange(buffer:Bytes, offset:Int, length:Int):Result<Void, IoError> {
		bytes.addBytes(buffer, offset, length);
		return Ok();
	}
}

/** SegmentedOutput writes every segment whole, in order. */
class SegmentedOutputMain {
	static function main():Void {
		var large = Bytes.alloc(100000), segments = new SegmentedBytes();
		for (index in 0...large.length)
			large.set(index, index * 7 & 0xFF);
		for (index in 0...3000)
			segments.addByte(index);
		segments.addShared(large);
		segments.addString("héllo");
		segments.addShared(large, large.length - 7);
		var out = new Collected();
		SegmentedOutput.writeStream(segments, out);
		var written = out.bytes.getBytes();
		if (written.length != segments.length || written.compare(segments.toBytes()) != 0)
			throw "a segmented write must give the bytes in order";
		out = new Collected();
		SegmentedOutput.writeStream(new SegmentedBytes(), out);
		if (out.bytes.length != 0)
			throw "no segments write nothing";
		Sys.println("PASS: SegmentedOutput");
	}
}
