package runtime;

/** Opaque native handle distinguished by its compile-time ABI tag. */
@:hlType("nativeAbstract")
extern abstract NativeHandle<T>(Dynamic) {}
