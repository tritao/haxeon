package editor.debug;

import std.process.Environment;
import std.time.Clock;


/** Opt-in diagnostics of the debugger and its adapter: one JSON object a line, appended to the file `HL_DEBUG_TRACE` names. */
class DebugTrace {
	public static function write(component:String, event:String, ?fields:Dynamic):Void {
		var path = Environment.variable("HL_DEBUG_TRACE");
		if (path == null || path.isEmpty())
			return;
		var record:Dynamic = {
			timestamp: Date.now().toString(),
			monotonic: Clock.unixTime(),
			component: component,
			event: event,
			fields: fields
		};
		try {
			var output = sys.io.File.append(path);
			output.writeString(haxe.Json.stringify(record) + "\n");
			output.close();
		} catch (_:Exception) {}
	}
}
