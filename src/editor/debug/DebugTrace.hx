package editor.debug;

/** Opt-in diagnostics of the debugger and its adapter: one JSON object a line, appended to the file `HL_DEBUG_TRACE` names. */
class DebugTrace {
	public static function write(component:String, event:String, ?fields:Dynamic):Void {
		var path = Sys.getEnv("HL_DEBUG_TRACE");
		if (path == null || path.length == 0)
			return;
		var record:Dynamic = {
			timestamp: Date.now().toString(),
			monotonic: haxe.Timer.stamp(),
			component: component,
			event: event,
			fields: fields
		};
		try {
			var output = sys.io.File.append(path);
			output.writeString(haxe.Json.stringify(record) + "\n");
			output.close();
		} catch (_:haxe.Exception) {}
	}
}
