import compiler.core.SegmentedOutput;
import haxe.io.Bytes;
import haxe.io.BytesOutput;
import std.bytes.SegmentedBytes;

private class ShortOutput extends BytesOutput {
	override public function writeBytes(bytes:Bytes, pos:Int, len:Int):Int
		return super.writeBytes(bytes, pos, len > 37 ? 37 : len);
}

/** SegmentedOutput writes every segment whole, also to an output that takes a few bytes at a time. */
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
		var out = new ShortOutput();
		SegmentedOutput.write(segments, out);
		var written = out.getBytes();
		if (written.length != segments.length || written.compare(segments.toBytes()) != 0)
			throw "a segmented write must give the bytes in order";
		out = new ShortOutput();
		SegmentedOutput.write(new SegmentedBytes(), out);
		if (out.getBytes().length != 0)
			throw "no segments write nothing";
		Sys.println("PASS: SegmentedOutput");
	}
}
