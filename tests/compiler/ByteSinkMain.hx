import haxe.io.Bytes;
import haxe.io.BytesOutput;
import portable.io.ByteSink;
import portable.io.SegmentedBytes;

private class ShortOutput extends BytesOutput {
	override public function writeBytes(bytes:Bytes, pos:Int, len:Int):Int
		return super.writeBytes(bytes, pos, len > 37 ? 37 : len);
}

/** ByteSink writes the bytes a BytesOutput would, copies what it is given unless told it may share it, and finishes into segments. */
class ByteSinkMain {
	static function main():Void {
		var sink = new ByteSink(), plain = new BytesOutput();
		plain.bigEndian = false;
		var large = Bytes.alloc(100000),
			medium = Bytes.alloc(5000),
			small = Bytes.alloc(100);
		for (index in 0...large.length)
			large.set(index, index * 7 & 0xFF);
		for (index in 0...medium.length)
			medium.set(index, index * 13 & 0xFF);
		for (index in 0...small.length)
			small.set(index, index);
		sink.writeByte(5);
		plain.writeByte(5);
		sink.writeInt32(0x12345678);
		plain.writeInt32(0x12345678);
		sink.writeInt32(-2);
		plain.writeInt32(-2);
		sink.writeDouble(1.5);
		plain.writeDouble(1.5);
		sink.writeString("héllo");
		plain.writeString("héllo");
		sink.appendShared(large);
		plain.write(large);
		for (index in 0...3000) {
			sink.writeByte(index);
			plain.writeByte(index);
		}
		sink.appendShared(medium);
		plain.write(medium);
		sink.appendShared(small);
		plain.write(small);
		sink.writeBytes(large, 100, 90000);
		plain.writeBytes(large, 100, 90000);
		var partial = new ByteSink();
		partial.appendSegments(new SegmentedBytes([large], [large.length - 7], large.length - 7));
		var prefix = partial.finish();
		expect(prefix.segmentCount == 1 && prefix.segmentBytes(0) == large, "share a large partially filled segment");
		expect(prefix.flatten().compare(large.sub(0, large.length - 7)) == 0, "exclude unused segment capacity");
		sink.appendSegments(prefix);
		plain.writeBytes(large, 0, large.length - 7);
		var result = sink.finish(), expected = plain.getBytes();
		expect(result.length == expected.length && sink.length == expected.length, "length counts everything written");
		expect(result.flatten().compare(expected) == 0, "the same bytes as BytesOutput");
		expect(result.equals(SegmentedBytes.ofBytes(expected)), "equal to the same bytes in one segment");
		var out = new ShortOutput();
		result.writeTo(out);
		expect(out.getBytes().compare(expected) == 0, "writeTo streams the same bytes");

		var copying = new ByteSink();
		copying.write(large);
		large.set(0, 255 - large.get(0));
		expect(copying.finish().flatten().get(0) != large.get(0),
			"write copies: changing the buffer afterwards does not change the result");
		var sharing = new ByteSink();
		sharing.appendShared(large);
		expect(sharing.finish().flatten() == large, "one shared buffer comes back as the very buffer");
		expect(new ByteSink().finish().length == 0, "nothing written is empty");

		// A shared segment between small writes must not cost a chunk each: many of them stay close to their own size.
		var many = new ByteSink();
		for (index in 0...200) {
			many.writeByte(index);
			many.appendShared(medium);
		}
		expect(many.finish().length == 200 * 5001, "interleaved writes keep all bytes");

		var strings = new ByteSink();
		var big = new StringBuf();
		for (_ in 0...2000)
			big.add("€");
		for (padding in [253, 250, 0]) {
			var expected = new BytesOutput();
			expected.bigEndian = false;
			var pad = Bytes.alloc(padding);
			strings.write(pad);
			expected.write(pad);
			for (text in ["é🐝", "", "ascii", big.toString()]) {
				var utf8 = Bytes.ofString(text);
				expected.writeInt32(utf8.length);
				expected.write(utf8);
				strings.writeLengthPrefixedString(text);
			}
			expect(strings.flattenAndReset().compare(expected.getBytes()) == 0,
				"UTF-8 length and content after " + padding + " bytes");
		}

		// Varints.
		var varints = new ByteSink();
		for (value in [0, 1, 127, 128, 300, 16383, 16384, 0x7FFFFFFF])
			varints.writeUnsignedVarint(value);
		for (value in [0, 1, -1, 63, 64, -64, -65, 8191, -8192, 2147483647, -2147483648])
			varints.writeSignedVarint(value);
		var bytes = varints.finish().flatten();
		var position = 0;
		function readUnsigned():Int {
			var value = 0, shift = 0, current;
			do {
				current = bytes.get(position++);
				value |= (current & 0x7F) << shift;
				shift += 7;
			} while ((current & 0x80) != 0);
			return value;
		}
		function readSigned():Int {
			var value = 0, shift = 0, current;
			do {
				current = bytes.get(position++);
				value |= (current & 0x7F) << shift;
				shift += 7;
			} while ((current & 0x80) != 0);
			if (shift < 32 && (current & 0x40) != 0)
				value |= -1 << shift;
			return value;
		}
		for (value in [0, 1, 127, 128, 300, 16383, 16384, 0x7FFFFFFF])
			expect(readUnsigned() == value, "unsigned varint " + value);
		for (value in [0, 1, -1, 63, 64, -64, -65, 8191, -8192, 2147483647, -2147483648])
			expect(readSigned() == value, "signed varint " + value);
		expect(position == bytes.length, "varints consume exactly their bytes");
		contiguous();
		Sys.println("PASS: ByteSink and SegmentedBytes");
	}

	/** A contiguous sink writes what one of segments does, in one buffer that it keeps. */
	static function contiguous():Void {
		var sink = new ByteSink(true), segments = new ByteSink(), large = Bytes.alloc(300000);
		for (index in 0...large.length)
			large.set(index, index * 7);
		for (round in 0...2) {
			sink.clear();
			for (target in [sink, segments]) {
				for (index in 0...5000) {
					target.writeByte(index);
					target.writeInt32(index * 0x01020304);
					target.writeFloat(index / 4);
					target.writeDouble(index / 8);
					target.writeUnsignedVarint(index * 1000);
					target.writeSignedVarint(-index);
				}
				target.writeString("é🐝");
				target.writeLengthPrefixedString("ascii");
				target.appendShared(large);
			}
			var expected = segments.flattenAndReset();
			expect(sink.length == expected.length, "the length of contiguous writes");
			expect(sink.storage().sub(0, sink.length).compare(expected) == 0, "contiguous writes give the same bytes");
			expect(sink.finish().flatten().compare(expected) == 0 && sink.length == expected.length,
				"finish copies a contiguous sink and leaves it");
		}
		var kept = sink.storage();
		large.set(0, 1);
		expect(sink.flattenAndReset().length > large.length && sink.length == 0, "flattenAndReset empties it");
		sink.write(large);
		expect(sink.storage() == kept, "an emptied sink writes into the buffer it had");

		// A size before what it measures, at each length it can take, and nested.
		for (count in [0, 1, 127, 128, 16383, 16384, 300000]) {
			sink.clear();
			sink.writeByte(9);
			var outer = sink.length;
			sink.writeByte(8);
			var inner = sink.length;
			sink.writeBytes(large, 0, count);
			sink.endSized(inner);
			sink.writeByte(7);
			sink.endSized(outer);
			var measured = new ByteSink();
			measured.writeByte(8);
			measured.writeUnsignedVarint(count);
			measured.writeBytes(large, 0, count);
			measured.writeByte(7);
			var part = measured.finish().flatten(), expected = new ByteSink();
			expected.writeByte(9);
			expected.writeUnsignedVarint(part.length);
			expected.write(part);
			expect(sink.finish().flatten().compare(expected.finish().flatten()) == 0, 'the size of $count bytes');
		}
		sink.clear(3);
		expect(sink.length == 3, "clear keeps the first bytes");
		sink.release();
		sink.writeByte(5);
		expect(sink.length == 1 && sink.storage().get(0) == 5, "a released sink can be written again");
		for (misuse in [() -> sink.clear(2), () -> sink.endSized(2), () -> new ByteSink().clear(),
			() -> new ByteSink().endSized(0),
			() -> {
				new ByteSink().storage();
			}]) {
			var failed = false;
			try
				misuse()
			catch (_:haxe.Exception)
				failed = true;
			expect(failed, "a misuse of a contiguous sink throws");
		}
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
