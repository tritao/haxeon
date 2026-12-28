package portable.io;

import haxe.io.Bytes;

#if haxeon
/** Writes the UTF-8 bytes of a string into a range reserved using value.byteLength(). */
@:hlNative("haxeon_runtime", "__bytes_set_utf8")
extern function write(bytes:Bytes, pos:Int, value:String):Void;
#end

/** How many bytes `text` takes in UTF-8. */
inline function lengthOf(text:String):Int
	return #if haxeon text.byteLength() #else Bytes.ofString(text).length #end;

#if (haxeon && hl)
/**
 * The UTF-8 of `text`, to read and never to write: a string holds UTF-8, so these are its own bytes, which a write would change
 * under every holder of the string.
 */
@:hlNative("haxeon_runtime", "__bytes_over_string")
extern function bytesOf(text:String):Bytes;
#else
/** The UTF-8 of `text`, to read and never to write, as on HashLink it is not a copy. */
inline function bytesOf(text:String):Bytes
	return Bytes.ofString(text);
#end
