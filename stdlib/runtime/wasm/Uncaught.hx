package runtime.wasm;

#if !wasm
#error "runtime.wasm is the Wasm host's: only a Wasm module has it"
#end

/**
 * What a host reports when an exception escapes the guest. The host catches it with the guest's exception tag, passes
 * the thrown value to `text`, and reads that text a byte at a time, which needs no import and no knowledge of either
 * backend's layout; it prints "Uncaught exception: " and the text, as HashLink does (haxeon-host.js `uncaughtText`).
 */
class Uncaught {
	/**
	 * The thrown `value` as text: an exception's message, or a thrown string. Another value gives null, and the host
	 * names no text: writing any value (`Std.string`) would put every formatter into every guest.
	 */
	@:expose public static function text(value:Dynamic):Null<String>
		return value is Exception ? (value:Exception).message : value is String ? (value:String) : null;

	/** The number of UTF-8 bytes in `text`. */
	@:expose public static function byteLength(text:String):Int
		return utf8Length(text);

	/** The UTF-8 byte of `text` at `index`. */
	@:expose public static function byteAt(text:String, index:Int):Int
		return utf8ByteAt(text, index);
}

@:hlNative("haxeon_runtime", "__string_byte_at")
internal extern function utf8ByteAt(text:String, offset:Int):Int;

@:hlNative("haxeon_runtime", "__string_utf8_length")
internal extern function utf8Length(text:String):Int;
