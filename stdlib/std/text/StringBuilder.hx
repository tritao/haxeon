package std.text;

#if wasm
/** Text built a part at a time: appending is cheap, and `toString` joins the parts once. */
class StringBuilder {
	final buffer = new std.bytes.BytesBuffer();
	var count = 0;

	/** How many code units the text holds, as `String.length` counts them: UTF-16 units, on every target. */
	public var length(get, never):Int;

	/** An empty builder. */
	public inline function new() {}

	inline function get_length():Int
		return count;

	/** Appends `text`. */
	public inline function append(text:String):Void {
		buffer.addString(text);
		count += text.length;
	}

	/** Appends the character whose code is `code`. */
	@:noWarning("throw-non-exception")
	public function appendChar(code:Int):Void {
		if ((code >= 0xD800 && code <= 0xDFFF) || code >= 0x110000)
			throw "Invalid unicode char " + code;
		if (code < 0)
			return;
		if (code < 0x80) {
			buffer.addByte(code);
			count++;
		} else if (code < 0x800) {
			buffer.addByte(0xc0 | (code >> 6));
			buffer.addByte(0x80 | (code & 0x3f));
			count++;
		} else if (code < 0x10000) {
			buffer.addByte(0xe0 | (code >> 12));
			buffer.addByte(0x80 | ((code >> 6) & 0x3f));
			buffer.addByte(0x80 | (code & 0x3f));
			count++;
		} else if (code <= 0x10ffff) {
			buffer.addByte(0xf0 | (code >> 18));
			buffer.addByte(0x80 | ((code >> 12) & 0x3f));
			buffer.addByte(0x80 | ((code >> 6) & 0x3f));
			buffer.addByte(0x80 | (code & 0x3f));
			count += 2;
		}
	}

	/** Appends `len` code units of `text` from `pos`, or the rest of `text` without `len`, as `substr` takes them. */
	public inline function appendSub(text:String, pos:Int, ?len:Int):Void
		append(len == null ? text.substr(pos) : text.substr(pos, len));

	/** The text built so far. The builder is unchanged and can be appended to. */
	public function toString():String
		return buffer.getBytes().toString();
}
#else
private typedef BufferHandle = hl.Abstract<"hx_string_buffer">;

@:hlNative("haxeon_runtime", "__string_buffer_new")
internal extern function bufferNew():BufferHandle;

@:hlNative("haxeon_runtime", "__string_buffer_add")
internal extern function bufferAdd(buffer:BufferHandle, value:String):Void;

@:hlNative("haxeon_runtime", "__string_buffer_add_char")
internal extern function bufferAddChar(buffer:BufferHandle, code:Int):Void;

@:hlNative("haxeon_runtime", "__string_buffer_add_sub")
internal extern function bufferAddSub(buffer:BufferHandle, value:String, pos:Int, len:Int):Void;

@:hlNative("haxeon_runtime", "__string_buffer_length")
internal extern function bufferLength(buffer:BufferHandle):Int;

@:hlNative("haxeon_runtime", "__string_buffer_to_string")
internal extern function bufferToString(buffer:BufferHandle):String;

/**
 * Text built a part at a time. What is appended is copied into one growing buffer in the runtime, so a part does not stay
 * alive until `toString`.
 */
class StringBuilder {
	final buffer:BufferHandle;

	/** How many code units the text holds, as `String.length` counts them: UTF-16 units, on every target. */
	public var length(get, never):Int;

	/** An empty builder. */
	public inline function new()
		buffer = bufferNew();

	inline function get_length():Int
		return bufferLength(buffer);

	/** Appends `text`. */
	public inline function append(text:String):Void
		bufferAdd(buffer, text);

	/** Appends the character whose code is `code`. */
	public inline function appendChar(code:Int):Void
		bufferAddChar(buffer, code);

	/** Appends `len` code units of `text` from `pos`, or the rest of `text` without `len`, as `substr` takes them. */
	public inline function appendSub(text:String, pos:Int, ?len:Int):Void
		bufferAddSub(buffer, text, pos, len == null ? 0x7FFFFFFF : len);

	/** The text built so far. The builder is unchanged and can be appended to. */
	public inline function toString():String
		return bufferToString(buffer);
}
#end
