package std.net;

/** Which direction of a connection `TcpStream.shutdown` ends. */
enum Shutdown {
	/** Reading: further reads answer the end at once. */
	Read;

	/** Writing: the peer reads the end of the stream after what was written. */
	Write;

	/** Both. */
	Both;
}
