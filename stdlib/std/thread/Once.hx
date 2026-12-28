package std.thread;

/**
 * A value made at most once, by the first thread that asks for it, and shared by every thread from then on. A static holds
 * one to make a value when it is first needed rather than when the program starts:
 *
 * ```haxe
 * static final NAMES = Once<ReadonlyArray<String>>();
 *
 * static function names():ReadonlyArray<String>
 * 	return NAMES.get(() -> loadNames());
 * ```
 *
 * Once made, the value is never replaced, and reading it takes no lock. `Once` guards the making only: a value that can
 * change, such as an `Array`, belongs in a `Guarded`.
 */
@:threadSafe
class Once<T> {
	final mutex = Mutex();
	/** Set after `slot`, and read before it: a thread that reads true reads the finished value. */
	final made = AtomicBool();
	var slot:Null<OnceValue<T>> = null;
	/** Whether the thread holding `mutex` is running a `make`. */
	var making = false;

	/** A value not made yet. */
	public function new() {}

	/**
	 * The value, made by `make` if there is none yet. Threads that ask while another makes it wait for that one, so one
	 * `make` makes the value. If `make` throws, there is still no value, and the next call runs its own `make`. A `make`
	 * that asks the same `Once` for its value throws.
	 */
	public function get(make:() -> T):T {
		final stored = published();
		return stored != null ? stored.value : makeOnce(make);
	}

	/** The value as `get` answers it, by a `make` that can fail: after an `Err` there is still no value, as after a throw. */
	public function getOrTry<E>(make:() -> Result<T, E>):Result<T, E> {
		final stored = published();
		return stored != null ? Ok(stored.value) : tryMakeOnce(make);
	}

	/** The value, or null if there is none yet. Never waits. */
	public function getOrNull():Null<T> {
		final stored = published();
		return stored != null ? stored.value : null;
	}

	/** Whether the value has been made, which tells one that is null from none. Never waits. */
	public function isInitialized():Bool
		return made.load();

	function published():Null<OnceValue<T>>
		return made.load() ? slot : null;

	function makeOnce(make:() -> T):T {
		mutex.acquire();
		defer mutex.release();
		final stored = published();
		if (stored != null)
			return stored.value;
		startMaking();
		defer making = false;
		return publish(make());
	}

	function tryMakeOnce<E>(make:() -> Result<T, E>):Result<T, E> {
		mutex.acquire();
		defer mutex.release();
		final stored = published();
		if (stored != null)
			return Ok(stored.value);
		startMaking();
		defer making = false;
		return Ok(publish(try make()));
	}

	/** The lock is recursive, so a `make` that asks for its own value gets here instead of waiting for itself. */
	function startMaking():Void {
		if (making)
			throw Exception("the function that makes a Once's value asked for that value");
		making = true;
	}

	function publish(value:T):T {
		slot = OnceValue(value);
		made.store(true);
		return value;
	}
}

/** What a `Once` made, apart from having made nothing: `T` may be nullable, or a value without a null. */
private class OnceValue<T> {
	public function new(public final value:T) {}
}
