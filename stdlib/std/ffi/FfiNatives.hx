package std.ffi;

#if wasm
#error "std.ffi calls C functions of shared libraries: it is not available on Wasm"
#end
// The runtime's C call bridge (native/ffi/native_call.c): open a shared library, resolve a symbol with a signature, call
// it. Each answers its value, or null or a non-zero status after recording why, which `lastError` reads back.

/** An open shared library. */
internal typedef LibraryHandle = runtime.NativeHandle<"native_library">;

/** A resolved symbol with its prepared signature. */
internal typedef FunctionHandle = runtime.NativeHandle<"native_function">;

@:hlNative("haxeon_runtime", "native_open")
internal extern function open(path:runtime.RawBytes, length:Int):Null<LibraryHandle>;

@:hlNative("haxeon_runtime", "native_close")
internal extern function close(library:LibraryHandle):Bool;

@:hlNative("haxeon_runtime", "native_resolve")
internal extern function resolve(library:LibraryHandle, symbol:runtime.RawBytes, symbolLength:Int,
		arguments:runtime.RawBytes,
		argumentCount:Int, result:Int):Null<FunctionHandle>;

@:hlNative("haxeon_runtime", "native_call")
internal extern function call(fn:FunctionHandle, arguments:runtime.RawBytes, argumentLength:Int,
		output:runtime.RawBytes,
		outputLength:Int):Int;

@:hlNative("haxeon_runtime", "native_last_error")
internal extern function lastError():String;
