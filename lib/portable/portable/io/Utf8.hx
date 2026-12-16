package portable.io;

import haxe.io.Bytes;

#if haxeon
/** Writes the UTF-8 bytes of a string into a range reserved using value.byteLength(). */
@:hlNative("haxeon_runtime", "__bytes_set_utf8")
extern function write(bytes:Bytes, pos:Int, value:String):Void;
#end
