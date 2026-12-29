package editor.debug;

/** A `ByteReader` needed more bytes than its source has: the stream ended or failed, or a frame is not whole yet. */
class EndOfInput extends Exception {
	public function new()
		super("Eof");
}
