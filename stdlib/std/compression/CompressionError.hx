package std.compression;

/** Why a compression or decompression operation failed (`Lz4`). */
enum CompressionError {
	/** The compressed input is malformed, corrupted, or out of bounds. */
	InvalidInput(message:String);

	/** The compressed input ended before the expected header or block was complete. */
	Truncated;

	/** The decompressed output size does not match the expected length. */
	LengthMismatch(expected:Int, actual:Int);

	/** The underlying codec failed to compress or decompress the input. */
	Failed(message:String);

	/** The operation is not supported on this target. */
	Unsupported;

	/** The failure in a few words, for a message. */
	public function describe():String
		return switch this {
			case InvalidInput(message): message;
			case Truncated: "truncated compressed input";
			case LengthMismatch(expected, actual): 'decompressed length $actual does not match expected $expected';
			case Failed(message): message;
			case Unsupported: "compression is not supported on this target";
		}
}
