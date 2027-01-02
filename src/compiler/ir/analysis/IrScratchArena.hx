package compiler.ir.analysis;

import std.memory.Arena;
import std.memory.Arena.ArenaMark;

/**
 * The calling thread's arena for the flat tables an analysis of one function needs while it runs: bit rows by block, lists built
 * before they are copied out at their length. The tables cost the collector nothing, and the next function reuses their memory.
 *
 * An analysis takes the arena, saves its position, allocates, and gives everything back with `release` before it returns:
 *
 * ```haxe
 * var arena = IrScratchArena.worker(), mark = arena.save();
 * var rows = arena.alloc<Int>(blocks * words);
 * rows.fill(0); // reused memory holds what was last written there
 * ...
 * IrScratchArena.release(arena, mark);
 * ```
 *
 * Scopes nest, so an analysis may run another. A view must not be read after its scope's `release`, which the compiler does not
 * check, and cannot be kept in a field, which it does: tables a pass keeps in its fields stay arrays (`IrPassScratch`).
 */
class IrScratchArena {
	@:processWide("per-thread arena for the scratch of one function's analysis")
	static final threadArena = new std.thread.ThreadLocal<Null<Arena>>();

	/** The most a thread keeps between functions: past it the arena goes back to its first chunk, so one huge function pins nothing. */
	static inline final KEPT_BYTES = 1 << 20;

	public static function worker():Arena {
		var current = threadArena.value;
		if (current == null) {
			current = new Arena();
			threadArena.value = current;
		}
		return current;
	}

	/** Gives back what was allocated since `mark`; the outermost scope also gives back what is past `KEPT_BYTES`. */
	public static function release(arena:Arena, mark:ArenaMark):Void {
		arena.restore(mark);
		if (arena.capacityBytes() > KEPT_BYTES && arena.usedBytes() == 0)
			arena.trim();
	}

	/**
	 * Disposes and releases the calling thread's scratch arena when no analysis scope is active on it.
	 * An arena with active allocations (`usedBytes() > 0`) is left intact.
	 */
	public static function releaseThreadScratch():Void {
		var current = threadArena.value;
		if (current != null && !current.isDisposed() && current.usedBytes() == 0) {
			current.dispose();
			threadArena.value = null;
		}
	}
}
