package std.thread;

/** Why a value was not sent or received (`Channel`). */
enum ChannelError {
	/** The channel is closed: nothing more is sent, and every value sent before has been received. */
	Closed;

	/** A bounded channel holds as many values as it can (`trySend`). */
	Full;

	/** No value is waiting (`tryReceive`). */
	Empty;

	/** No value came within the time given (`receive` with a timeout). */
	TimedOut;
}
