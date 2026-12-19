package haxeon;

#if wasm
#error "haxeon.Script is not available on Wasm: it runs programs, which a Wasm module cannot start"
#end

/** Compatibility alias for `std.script.Script`. */
typedef Script = std.script.Script;

/** Compatibility alias for `std.script.Script.ScriptRunOptions`. */
typedef ScriptRunOptions = std.script.Script.ScriptRunOptions;

/** Compatibility alias for `std.script.Script.ScriptJob`. */
typedef ScriptJob = std.script.Script.ScriptJob;
