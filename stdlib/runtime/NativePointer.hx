package runtime;

import runtime.NativeHandle;

/** Lifetime operations for opaque pointers returned through HXI. */
@:hlNative("haxeon_runtime")
class NativePointer {
	/** Releases an owned pointer once. Borrowed and already-closed pointers return false. */
	public static function native_pointer_close(pointer:runtime.NativeHandle<"native_pointer">):Bool
		return false;

	/** Reports whether the address has been released or was originally null. */
	public static function native_pointer_is_closed(pointer:runtime.NativeHandle<"native_pointer">):Bool
		return true;
}
