package std.thread;

import runtime.NativeHandle;

#if wasm
/** A value each thread has its own of, on a Wasm module, which runs on one thread: that thread's value, null until it sets one. */
@:threadSafe
class ThreadLocal<T> {
	/** The thread's value, or null before it sets one. */
	public var value:Null<T> = null;

	/** A value the thread has not set yet. */
	public function new() {}
}
#else

/** A value each thread has its own of: null for a thread until it sets one. A thread's value is kept alive while it holds it. */
@:threadSafe
class ThreadLocal<T> {
	/** The calling thread's value, or null before it sets one. */
	public var value:Null<T> {
		get return nativeTlsGet(handle);
		set(value) {
			nativeTlsSet(handle, value);
			return value;
		}
	}

	final handle:runtime.NativeHandle<"hl_tls">;

	/** A value no thread has set yet. */
	public function new()
		handle = nativeTlsAlloc(true);


}

@:hlNative("std", "tls_alloc")
internal extern function nativeTlsAlloc(gcValue:Bool):runtime.NativeHandle<"hl_tls">;

@:hlNative("std", "tls_get")
internal extern function nativeTlsGet<T>(tls:runtime.NativeHandle<"hl_tls">):Null<T>;

@:hlNative("std", "tls_set")
internal extern function nativeTlsSet<T>(tls:runtime.NativeHandle<"hl_tls">, value:Null<T>):Void;
#end
