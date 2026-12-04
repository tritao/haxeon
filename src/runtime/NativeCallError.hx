package runtime;

/** Failure to load, resolve, prepare, or invoke an ordinary native symbol. */
class NativeCallError extends haxe.Exception {
	/** The failure the bridge recorded for this thread's last native call. */
	public static function last():NativeCallError
		return new NativeCallError(NativeCallApi.native_last_error());
}
