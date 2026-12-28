package compiler.core;

/** Cooperative cancellation shared by compiler and editor-service requests. */
class CancellationToken {
	public var cancelled(get, never):Bool;

	var requested:Bool = false;
	final mutex = new sys.thread.Mutex();

	function get_cancelled():Bool {
		mutex.acquire();
		var value = requested;
		mutex.release();
		return value;
	}

	public function new() {}

	public function cancel():Void {
		mutex.acquire();
		requested = true;
		mutex.release();
	}

	public function check():Void {
		if (cancelled)
			throw new CancellationError();
	}
}
