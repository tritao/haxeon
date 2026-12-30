package std.bytes;

/** Thrown by a `BytesReader` read that needs more bytes than are left. */
class EndOfBytes extends Exception {
	/** The failure of a read past the end. */
	public function new()
		super("Eof");
}
