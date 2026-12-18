package runtime.memory;

/**
	A fence between what a thread wrote and what it writes next: every other thread sees the writes before `full()` ahead of
	those after it. A thread that reads a pointer stored after the fence, taking no lock, reads what the block it points to
	was given before it. Without one, a processor that orders its stores loosely may show the pointer first.
 */
@:only(hl)
class MemoryFence {
	public static inline function full():Void
		MemoryFenceNatives.memory_fence();
}

/** HashLink's standard library call behind `MemoryFence`. */
@:hlNative("std")
private class MemoryFenceNatives {
	public static function memory_fence():Void {}
}
