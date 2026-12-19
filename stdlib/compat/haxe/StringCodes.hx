package haxe;

#if wasm
/** Legacy `haxe.StringCodes.fromCharCode` forwarding shim for `runtime.StringCodes.fromCharCode`. */
inline function fromCharCode(code:Int):String
	return runtime.StringCodes.fromCharCode(code);
#end
