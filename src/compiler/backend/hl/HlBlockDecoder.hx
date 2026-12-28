package compiler.backend.hl;

import haxe.Exception;
import haxe.io.Bytes;

/**
 * Decodes the LZ4 blocks of a module's sections in plain Haxe, for `HlStaticLink` in the VS Code debug adapter, which stock Haxe
 * builds to JavaScript: there is no `std.compression.Lz4Block` there. Haxeon's builds decode with that.
 */
class HlBlockDecoder {
	/** The `size` bytes that the block at `bytes[position, position + length)` decodes to; throws on a malformed block. */
	public static function decompress(bytes:Bytes, position:Int, length:Int, size:Int):Bytes {
		var end = position + length;
		if (position < 0 || length < 0 || size < 0 || length > bytes.length - position)
			throw new Exception("Invalid LZ4 block");
		if (length == 0) {
			if (size != 0)
				throw new Exception("Truncated LZ4 block");
			return Bytes.alloc(0);
		}
		var output = Bytes.alloc(size), at = position, written = 0;
		while (true) {
			if (at >= end)
				throw new Exception("Truncated LZ4 block");
			var token = bytes.get(at++), literals = token >>> 4;
			if (literals == 15) {
				var next = 255;
				while (next == 255) {
					if (at >= end)
						throw new Exception("Truncated LZ4 block");
					next = bytes.get(at++);
					if (literals > (end - at) - next || literals > (size - written) - next)
						throw new Exception("Invalid LZ4 literals");
					literals += next;
				}
			}
			if (literals > end - at || literals > size - written)
				throw new Exception("Invalid LZ4 literals");
			if (literals > 0) {
				output.blit(written, bytes, at, literals);
				at += literals;
				written += literals;
			}
			if (at == end)
				break;
			if (at + 2 > end)
				throw new Exception("Truncated LZ4 block");
			var offset = bytes.get(at) | (bytes.get(at + 1) << 8);
			at += 2;
			var match = (token & 15) + 4;
			if (match == 19) {
				var next = 255;
				while (next == 255) {
					if (at >= end)
						throw new Exception("Truncated LZ4 block");
					next = bytes.get(at++);
					if (match > (size - written) - next)
						throw new Exception("Invalid LZ4 match");
					match += next;
				}
			}
			if (offset == 0 || offset > written || match > size - written)
				throw new Exception("Invalid LZ4 match");
			if (offset >= match)
				output.blit(written, output, written - offset, match);
			else
				for (index in 0...match)
					output.set(written + index, output.get(written - offset + index));
			written += match;
		}
		if (written != size)
			throw new Exception("LZ4 block does not decode to its size");
		return output;
	}
}
