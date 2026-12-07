package compiler.core;

/** Cooperative cancellation shared by compiler and editor-service requests. */
class CancellationToken {
	public var cancelled(get, never):Bool;

	var requested:Bool = false;
	var deadline:Float = -1.0;
	#if (target.threaded && !eval)
	final mutex = new sys.thread.Mutex();
	#end

	function get_cancelled():Bool {
		#if (target.threaded && !eval)
		mutex.acquire();
		#end
		if (!requested && deadline >= 0.0 && Sys.time() >= deadline)
			requested = true;
		var value = requested;
		#if (target.threaded && !eval)
		mutex.release();
		#end
		return value;
	}

	public function new() {}

	public function cancel():Void {
		#if (target.threaded && !eval)
		mutex.acquire();
		#end
		requested = true;
		#if (target.threaded && !eval)
		mutex.release();
		#end
	}

	/** Cancels this token automatically after `seconds` have elapsed (keeping any earlier deadline). */
	public function cancelAfter(seconds:Float):Void {
		var target = Sys.time() + seconds;
		#if (target.threaded && !eval)
		mutex.acquire();
		#end
		if (deadline < 0.0 || target < deadline)
			deadline = target;
		#if (target.threaded && !eval)
		mutex.release();
		#end
	}

	public function check():Void {
		if (cancelled)
			throw new CancellationError();
	}
}
