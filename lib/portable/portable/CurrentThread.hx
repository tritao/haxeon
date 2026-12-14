package portable;

/** What the calling thread says about itself, whichever compiler built the program. */
class CurrentThread {
	/** Names it for debuggers, crash dumps and profiler captures. */
	public static function setName(name:String):Void {
		#if (haxeon && !wasm)
		std.thread.Thread.nameCurrent(name);
		#elseif (hl && target.threaded)
		sys.thread.Thread.current().setName(name);
		#end
	}

	/**
	 * Says someone is waiting on its work now (`std.thread.ThreadUrgency.Interactive`). A program stock Haxe built has no way to
	 * say it, and runs the thread as any other.
	 */
	public static function setInteractive():Void {
		#if (haxeon && !wasm)
		std.thread.Thread.setCurrentUrgency(std.thread.Thread.ThreadUrgency.Interactive);
		#end
	}

	/**
	 * Makes the thread survive another stack overflow after one it caught (`std.thread.Thread.recoverStackOverflow`). Call it
	 * where the stack is shallow. A program stock Haxe built cannot, and returns false.
	 */
	public static function recoverStackOverflow():Bool {
		#if (haxeon && !wasm)
		return std.thread.Thread.recoverStackOverflow();
		#else
		return false;
		#end
	}
}
