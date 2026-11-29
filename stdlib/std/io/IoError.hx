package std.io;

/**
 * Why an operation on an open stream failed: what a `Reader`'s or a `Writer`'s `Result` holds as its `Err`, whatever the
 * stream, a file, a pipe or a child's input (ADR 0007 section 10). Code that copies one stream to another handles one
 * error. What opens a stream keeps its own package's error, where the cases matter: a file that is not found
 * (`std.fs.FileError`), a program that cannot be started (`std.process.ProcessError`).
 */
enum IoError {
	/** The other end is gone: a pipe no one reads any more, a child's input after it exited, a connection the peer closed. */
	Closed;

	/** The operation waited longer than the stream allows. */
	TimedOut;

	/** The stream cannot do this: writing a file opened to read, seeking a pipe, reading the standard input on Wasm. */
	Unsupported;

	/** Another failure: the system's `code` (`errno`, or `GetLastError` on Windows) and its `message`. */
	Io(code:Int, message:String);

	/** The failure in a few words, for a message: `"closed"`, or an `Io`'s own message. */
	public function describe():String
		return switch this {
			case Closed: "closed";
			case TimedOut: "timed out";
			case Unsupported: "not supported";
			case Io(_, message): message;
		}
}
