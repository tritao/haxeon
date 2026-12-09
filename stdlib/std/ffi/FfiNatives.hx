package std.ffi;

#if wasm
#error "std.ffi calls C functions of shared libraries: it is not available on Wasm"
#end
// The runtime's C call bridge (native/runtime/native_call.c): open a shared library, resolve a symbol with a signature, call
// it. Each answers its value, or null or a non-zero status after recording why, which `lastError` reads back.

/** An open shared library. */
internal typedef LibraryHandle = hl.Abstract<"native_library">;

/** A resolved symbol with its prepared signature. */
internal typedef FunctionHandle = hl.Abstract<"native_function">;

@:hlNative("haxeon_runtime", "native_open")
internal extern function open(path:hl.Bytes, length:Int):Null<LibraryHandle>;

@:hlNative("haxeon_runtime", "native_close")
internal extern function close(library:LibraryHandle):Bool;

@:hlNative("haxeon_runtime", "native_resolve")
internal extern function resolve(library:LibraryHandle, symbol:hl.Bytes, symbolLength:Int, arguments:hl.Bytes,
		argumentCount:Int, result:Int):Null<FunctionHandle>;

@:hlNative("haxeon_runtime", "native_call")
internal extern function call(fn:FunctionHandle, arguments:hl.Bytes, argumentLength:Int, output:hl.Bytes,
		outputLength:Int):Int;

@:hlNative("haxeon_runtime", "native_last_error")
internal extern function lastError():String;
