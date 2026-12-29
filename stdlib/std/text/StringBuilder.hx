package std.text;

#if !wasm
import runtime.NativeHandle;
#else
import std.text.Storage;
#end

#if wasm
/** Text built a part at a time: appending is cheap, and `toString` joins the parts once. */
class StringBuilder {
	final buffer = std.bytes.BytesBuffer();

	/** An empty builder. */
	public inline function new() {}

	/** Appends `text`. */
	public inline function append(text:String):Void
		buffer.addString(text);

	/** Appends the bytes of `text` from offset `start` to `end`, both between code points. */
	internal inline function appendBytes(text:String, start:Int, end:Int):Void
		append(Storage.slice(text, start, end));

	/** How many UTF-8 bytes the text takes. */
	public inline function byteLength():Int
		return buffer.length;

	/** Appends the character whose code is `code`. */
	@:noWarning("throw-non-exception")
	public function appendChar(code:Int):Void {
		if ((code >= 0xD800 && code <= 0xDFFF) || code >= 0x110000)
			throw "Invalid unicode char " + code;
		if (code < 0)
			return;
		if (code < 0x80) {
			buffer.addByte(code);
		} else if (code < 0x800) {
			buffer.addByte(0xc0 | (code >> 6));
			buffer.addByte(0x80 | (code & 0x3f));
		} else if (code < 0x10000) {
			buffer.addByte(0xe0 | (code >> 12));
			buffer.addByte(0x80 | ((code >> 6) & 0x3f));
			buffer.addByte(0x80 | (code & 0x3f));
		} else if (code <= 0x10ffff) {
			buffer.addByte(0xf0 | (code >> 18));
			buffer.addByte(0x80 | ((code >> 12) & 0x3f));
			buffer.addByte(0x80 | ((code >> 6) & 0x3f));
			buffer.addByte(0x80 | (code & 0x3f));
		}
	}

	/** Appends `text` as a JSON string, in quotes; the digits of `\u00xx` are in upper case with `upper`. */
	internal function appendJson(text:String, upper:Bool):Void {
		buffer.addByte('"'.code);
		// Every character JSON escapes is one byte of UTF-8: the text between two of them is appended whole.
		final end = Storage.end(text);
		var start = 0;
		for (at in 0...end) {
			final code = Storage.byteAt(text, at);
			if (code >= 0x20 && code != '"'.code && code != "\\".code)
				continue;
			if (at > start)
				buffer.addString(Storage.slice(text, start, at));
			start = at + 1;
			buffer.addByte("\\".code);
			final letter = switch code {
				case 8: "b".code;
				case 9: "t".code;
				case 10: "n".code;
				case 12: "f".code;
				case 13: "r".code;
				case _: code < 0x20 ? "u".code : code;
			}
			buffer.addByte(letter);
			if (letter == "u".code) {
				final digit = code & 15;
				buffer.addByte("0".code);
				buffer.addByte("0".code);
				buffer.addByte("0".code + (code >> 4));
				buffer.addByte(digit < 10 ? "0".code + digit : (upper ? "A".code : "a".code) + digit - 10);
			}
		}
		buffer.addString(start == 0 ? text : Storage.slice(text, start, end));
		buffer.addByte('"'.code);
	}

	/** Appends `value` as `'$value'` gives it. */
	internal inline function appendInteger(value:Int64):Void
		append('$value');

	/** Appends `value` as `'$value'` gives it. */
	internal inline function appendNumber(value:Float):Void
		append('$value');

	/** The text built so far. The builder is unchanged and can be appended to. */
	public function toString():String
		return buffer.getBytes().toString();
}
#else
private typedef BufferHandle = runtime.NativeHandle<"hx_string_buffer">;

@:hlNative("haxeon_runtime", "__string_buffer_new")
internal extern function bufferNew():BufferHandle;

@:hlNative("haxeon_runtime", "__string_buffer_add")
internal extern function bufferAdd(buffer:BufferHandle, value:String):Void;

@:hlNative("haxeon_runtime", "__string_buffer_add_char")
internal extern function bufferAddChar(buffer:BufferHandle, code:Int):Void;

@:hlNative("haxeon_runtime", "__string_buffer_add_bytes")
internal extern function bufferAddBytes(buffer:BufferHandle, value:String, start:Int, end:Int):Void;

@:hlNative("haxeon_runtime", "__string_buffer_add_json")
internal extern function bufferAddJson(buffer:BufferHandle, value:String, upper:Bool):Void;

@:hlNative("haxeon_runtime", "__string_buffer_add_i64")
internal extern function bufferAddInteger(buffer:BufferHandle, value:Int64):Void;

@:hlNative("haxeon_runtime", "__string_buffer_add_f64")
internal extern function bufferAddNumber(buffer:BufferHandle, value:Float):Void;

@:hlNative("haxeon_runtime", "__string_buffer_byte_length")
internal extern function bufferByteLength(buffer:BufferHandle):Int;

@:hlNative("haxeon_runtime", "__string_buffer_to_string")
internal extern function bufferToString(buffer:BufferHandle):String;

/**
 * Text built a part at a time. What is appended is copied into one growing buffer in the runtime, so a part does not stay
 * alive until `toString`.
 */
class StringBuilder {
	final buffer:BufferHandle;

	/** An empty builder. */
	public inline function new()
		buffer = bufferNew();

	/** Appends `text`. */
	public inline function append(text:String):Void
		bufferAdd(buffer, text);

	/** Appends the bytes of `text` from offset `start` to `end`, both between code points. */
	internal inline function appendBytes(text:String, start:Int, end:Int):Void
		bufferAddBytes(buffer, text, start, end);

	/** How many UTF-8 bytes the text takes. */
	public inline function byteLength():Int
		return bufferByteLength(buffer);

	/** Appends the character whose code is `code`. */
	public inline function appendChar(code:Int):Void
		bufferAddChar(buffer, code);

	/** Appends `text` as a JSON string, in quotes; the digits of `\u00xx` are in upper case with `upper`. */
	internal inline function appendJson(text:String, upper:Bool):Void
		bufferAddJson(buffer, text, upper);

	/** Appends `value` as `'$value'` gives it, without making that text. */
	internal inline function appendInteger(value:Int64):Void
		bufferAddInteger(buffer, value);

	/** Appends `value` as `'$value'` gives it, without making that text. */
	internal inline function appendNumber(value:Float):Void
		bufferAddNumber(buffer, value);

	/** The text built so far. The builder is unchanged and can be appended to. */
	public inline function toString():String
		return bufferToString(buffer);
}
#end
