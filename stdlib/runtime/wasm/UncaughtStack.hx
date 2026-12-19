package runtime.wasm;

#if !wasm
#error "runtime.wasm is the Wasm host's: only a Wasm module has it"
#end
import std.text.StringBuilder;

/**
 * The stack lines a host prints under "Uncaught exception: " (runtime.wasm.Uncaught), compiled into a guest with host stacks
 * (`--wasm-host-stacks`) only, as it brings the call-stack code with it.
 */
class UncaughtStack {
	/** `\n  at <frame>` for each frame of the thrown `value`'s stack, as HashLink prints them; empty for another value. */
	@:expose public static function text(value:Dynamic):String {
		if (!(value is Exception))
			return "";
		var lines = new StringBuilder();
		for (frame in (value:Exception).stackTrace) {
			lines.append("\n  at ");
			if (frame.file != null && frame.line != null) {
				lines.append(frame.file);
				lines.append(":");
				lines.append('${frame.line}');
			} else if (frame.method != null) {
				if (frame.className != null) {
					lines.append(frame.className);
					lines.append(".");
				}
				lines.append(frame.method);
			} else if (frame.symbol != null) {
				lines.append(frame.symbol);
			} else {
				lines.append("<unknown>");
			}
		}
		return lines.toString();
	}
}
