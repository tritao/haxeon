package editor.debug;

import compiler.core.JsonText;
import std.fs.Files;
import std.json.JsonValue;
import std.process.Environment;
import std.time.Clock;
import std.time.DateTime;

/** Opt-in diagnostics of the debugger and its adapter: one JSON object a line, appended to the file `HL_DEBUG_TRACE` names. */
class DebugTrace {
	public static function write(component:String, event:String, ?fields:JsonRecord):Void {
		var path = Environment.variable("HL_DEBUG_TRACE");
		if (path == null || path.isEmpty())
			return;
		var record = new JsonRecord().text("timestamp", DateTime.now().toIso())
			.number("monotonic", Clock.unixTime())
			.text("component", component)
			.text("event", event)
			.field("fields", fields == null ? JsonValue.Null : fields.value());
		var writer = JsonText.writer();
		JsonText.write(writer, record.value());
		try {
			_ = Files.appendText(path, writer.toString() + "\n");
		} catch (_:Exception) {}
	}
}
