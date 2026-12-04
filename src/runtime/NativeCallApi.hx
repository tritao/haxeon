package runtime;

/** Private-by-convention HashLink entry points backing the ordinary C ABI bridge. Every static here binds to a runtime native. */
@:noCompletion
@:hlNative("haxeon_runtime")
class NativeCallApi {
	public static function native_open(path:hl.Bytes, length:Int):hl.Abstract<"native_library">
		return null;

	public static function native_close(library:hl.Abstract<"native_library">):Bool
		return false;

	public static function native_resolve(library:hl.Abstract<"native_library">, symbol:hl.Bytes, symbolLength:Int,
			arguments:hl.Bytes, argumentCount:Int,
			result:Int):hl.Abstract<"native_function">
		return null;

	public static function native_call(fn:hl.Abstract<"native_function">, arguments:hl.Bytes, argumentLength:Int,
			output:hl.Bytes, outputLength:Int):Int
		return -1;

	public static function native_last_error():String
		return null;

	public static function native_cxx_last_error(library:String):String
		return null;

	public static function native_pointer_alloc(size:Int):hl.Abstract<"native_pointer">
		return null;

	public static function native_pointer_close(pointer:hl.Abstract<"native_pointer">):Bool
		return false;

	public static function native_pointer_is_closed(pointer:hl.Abstract<"native_pointer">):Bool
		return true;
}
