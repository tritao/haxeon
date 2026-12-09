package std.ffi;

/** Why a shared library or one of its symbols could not be used. Each case carries the system's message. */
enum FfiError {
	/** The library could not be found or loaded. */
	OpenFailed(message:String);

	/** The library has no such symbol, or its signature could not be prepared. */
	ResolveFailed(message:String);

	/** The failure for a message: the system's own words. */
	public function describe():String
		return switch this {
			case OpenFailed(message) | ResolveFailed(message): message;
		}
}
