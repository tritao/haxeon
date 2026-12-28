package runtime;

#if !wasm
#error "runtime.RuntimeData is the module data the Wasm backends place; other targets have none"
#end

/**
 * Low-level immutable module data provided by the Wasm backends. wasm32 places the data in
 * linear memory; Wasm GC keeps it in an immutable i32 array, so `loadI32` addresses must be
 * 4-byte aligned offsets derived from `address`.
 */
extern class RuntimeData {
	/**
	 * Where the module data `hexChunks` spell, in hexadecimal, is placed: an address to give `loadI32`. The compiler
	 * places the data once.
	 */
	@:hlNative("haxeon_runtime", "__runtime_data_address") @:noGc
	public static function address(hexChunks:Array<String>):Int;

	/** Read the little-endian 32-bit word at an address inside data returned by `address`. */
	@:hlNative("haxeon_runtime", "__wasm_memory_load_i32") @:noGc
	public static function loadI32(address:Int):Int;

	/**
	 * A new string of `length` bytes for the runtime to fill, every byte, with `setAscii` before anything else sees it: the
	 * string is the only allocation.
	 */
	@:hlNative("haxeon_runtime", "__runtime_ascii_string")
	public static function asciiString(length:Int):String;

	/** Writes the ASCII code `code` at byte `index` of a string from `asciiString` that nothing else has seen yet. */
	@:hlNative("haxeon_runtime", "__runtime_set_ascii")
	public static function setAscii(text:String, index:Int, code:Int):Void;
}
