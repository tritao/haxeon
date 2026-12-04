package haxeon.wasm;

#if !wasm
#error "haxeon.wasm is the Wasm host's: only a Wasm module has it"
#end
import haxe.CallStack;

/**
 * The stack lines a host prints under "Uncaught exception: " (haxeon.wasm.Uncaught), compiled into a guest with host stacks
 * (`--wasm-host-stacks`) only, as it brings the call-stack code with it.
 */
class UncaughtStack {
	/** `\n  at <frame>` for each frame of the thrown `value`'s stack, as HashLink prints them; empty for another value. */
	@:expose public static function text(value:Dynamic):String {
		if (!(value is Exception))
			return "";
		var lines = new StringBuf();
		for (item in (value:Exception).stack.asArray()) {
			lines.add("\n  at ");
			lines.add(switch item {
				case Method(className, method): className == null ? method : className + "." + method;
				case Module(symbol): symbol;
				case FilePos(_, file, line, _): file + ":" + line;
				case CFunction: "a C function";
				case LocalFunction(index): "local function #" + index;
			});
		}
		return lines.toString();
	}
}
