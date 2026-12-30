package runtime.memory;

/**
	A fence between what a thread wrote and what it writes next: every other thread sees the writes before `full()` ahead of
	those after it. A thread that reads a pointer stored after the fence, taking no lock, reads what the block it points to
	was given before it. Without one, a processor that orders its stores loosely may show the pointer first.
 */
#if wasm
class MemoryFence {
	/** A no-op: WebAssembly runs one thread, which sees its own writes in order. */
	public static inline function full():Void {}
}
#else
@:only(hl)
class MemoryFence {
	/** Puts the fence here: every write of this thread before it is seen ahead of those after it. */
	public static inline function full():Void
		MemoryFenceNatives.memory_fence();
}

/** HashLink's standard library call behind `MemoryFence`. */
@:hlNative("std")
private class MemoryFenceNatives {
	public static function memory_fence():Void {}
}
#end
