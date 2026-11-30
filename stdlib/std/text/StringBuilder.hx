package std.text;

#if wasm
/** Text built a part at a time: appending is cheap, and `toString` joins the parts once. */
class StringBuilder {
	final parts:Array<String> = [];
	var count = 0;

	/** How many code units the text holds, as `String.length` counts them: UTF-16 units on HashLink, UTF-8 bytes on Wasm. */
	public var length(get, never):Int;

	/** An empty builder. */
	public inline function new() {}

	inline function get_length():Int
		return count;

	/** Appends `text`. */
	public inline function append(text:String):Void {
		parts.push(text);
		count += text.length;
	}

	/** Appends the character whose code is `code`. */
	public inline function appendChar(code:Int):Void
		append(String.fromCharCode(code));

	/** The text built so far. The builder is unchanged and can be appended to. */
	public function toString():String {
		// Wasm array joins concatenate the growing prefix: the UTF-8 parts are copied once instead.
		var chunks:Array<std.bytes.Bytes> = [], size = 0;
		for (part in parts) {
			var bytes = std.bytes.Bytes.ofString(part);
			chunks.push(bytes);
			size += bytes.length;
		}
		var output = std.bytes.Bytes.alloc(size), offset = 0;
		for (chunk in chunks) {
			output.blit(offset, chunk, 0, chunk.length);
			offset += chunk.length;
		}
		return output.toString();
	}
}
#else
private typedef BufferHandle = hl.Abstract<"realtime_string_buffer">;

@:hlNative("haxeon_runtime", "__string_buffer_new")
internal extern function bufferNew():BufferHandle;

@:hlNative("haxeon_runtime", "__string_buffer_add")
internal extern function bufferAdd(buffer:BufferHandle, value:String):Void;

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

	/** How many code units the text holds, as `String.length` counts them: UTF-16 units on HashLink, UTF-8 bytes on Wasm. */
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
		bufferAdd(buffer, String.fromCharCode(code));

	/** The text built so far. The builder is unchanged and can be appended to. */
	public inline function toString():String
		return bufferToString(buffer);
}
#end
