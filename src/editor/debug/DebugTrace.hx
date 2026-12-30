package editor.debug;

import compiler.core.DynamicJson;
import std.fs.Files;
import std.process.Environment;
import std.time.Clock;
import std.time.DateTime;

/** Opt-in diagnostics of the debugger and its adapter: one JSON object a line, appended to the file `HL_DEBUG_TRACE` names. */
class DebugTrace {
	public static function write(component:String, event:String, ?fields:Dynamic):Void {
		var path = Environment.variable("HL_DEBUG_TRACE");
		if (path == null || path.isEmpty())
			return;
		var record:Dynamic = {
			timestamp: DateTime.now().toIso(),
			monotonic: Clock.unixTime(),
			component: component,
			event: event,
			fields: fields
		};
		try {
			_ = Files.appendText(path, DynamicJson.stringify(record) + "\n");
		} catch (_:Exception) {}
	}
}
