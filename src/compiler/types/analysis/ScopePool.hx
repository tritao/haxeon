package compiler.types.analysis;

/**
 * The scopes of the functions a thread has typed, kept for the next function's: most functions have no closure, and nothing
 * refers to their scopes once they are typed. A body lends its scopes (`begin`) from when it is entered until it is typed
 * (`end`), and bodies nest, as typing one may type another it needs. Inside, `Scope.open` takes the next scope of the pool.
 *
 * Something may keep a scope past its function: a closure keeps the scope it is made in (`LocalFunction.declaredIn`), and so
 * does code left for the elaboration pass (`TypingSession.representId`). Typing either calls `keep`, and the body's scopes are
 * left to the collector at its end, as are those of a body that fails. They refer only to scopes of the same body, as typing
 * another never reads this one's. A generic body, whose context is kept to make each specialization, takes no scope of the
 * pool (`suspend`).
 */
final class ScopePool {
	@:processWide("per-thread scopes for the typing workers to reuse")
	static final threadPool = new std.thread.ThreadLocal<Null<ScopePool>>();

	/** The most scopes kept: a function with more makes the rest. */
	static inline final LIMIT = 256;

	/** The scopes, those of the bodies being typed first. */
	final scopes:Array<Scope> = [];

	/** How many of `scopes` the bodies being typed have taken. */
	var taken = 0;

	/** Where the innermost body's scopes start in `scopes`, or -1 while no scope may be taken. */
	var base = -1;

	/** Whether something may keep a scope of the innermost body. */
	var kept = false;

	function new() {}

	/** The calling thread's pool. */
	public static function worker():ScopePool {
		var current = threadPool.value;
		if (current == null) {
			current = new ScopePool();
			threadPool.value = current;
		}
		return current;
	}

	/** Drops the calling thread's pool (`ScopeScratch.release`). */
	public static function release():Void
		threadPool.value = null;

	/** A scope to reuse, or null when the caller is to make one. */
	@:allow(compiler.types.analysis.Scope)
	function take():Null<Scope> {
		if (base < 0 || taken >= LIMIT)
			return null;
		if (taken == scopes.length)
			scopes.push(new Scope());
		return scopes[taken++];
	}

	/** Starts a body that lends its scopes, until `end` or `abandon` with what this gives: the state around it. */
	public function begin():Int {
		var around = state();
		base = taken;
		kept = false;
		return around;
	}

	/** Starts a body whose scopes are kept: none is taken from the pool until `resume` with what this gives. */
	public function suspend():Int {
		var around = state();
		base = -1;
		kept = false;
		return around;
	}

	/** Something that outlives the body being typed may refer to its scopes. */
	public function keep():Void
		kept = true;

	/** Ends a body that is typed: its scopes are the next body's, unless something may keep one. */
	public function end(around:Int):Void {
		if (kept)
			abandon(around);
		else {
			for (index in base...taken)
				scopes[index].recycle();
			taken = base;
			restore(around);
		}
	}

	/** Ends a body whose scopes something may still refer to. */
	public function abandon(around:Int):Void {
		scopes.splice(base, taken - base);
		taken = base;
		restore(around);
	}

	/** Ends what `suspend` started. */
	public function resume(around:Int):Void
		restore(around);

	/** `base` and `kept` in one `Int`, so that a body's start allocates nothing. */
	inline function state():Int
		return ((base + 1) << 1) | (kept ? 1 : 0);

	inline function restore(around:Int):Void {
		base = (around >> 1) - 1;
		kept = (around & 1) != 0;
	}
}
