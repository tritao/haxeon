package cli.live;

import compiler.core.JsonText;
import platform.Console;
import platform.HostFiles;
import std.json.JsonWriter;
import std.process.Environment;
import std.time.Clock;

/**
	What `haxeon run --watch` does with each edit, one JSON object per line in `<output>.watch-events.jsonl`, for the
	watched app and for tools. The console says the same things, but nothing reads the console. The watcher passes the
	path to the app it launches in `HAXEON_WATCH_EVENTS`; a live host (`LiveHost`) inherits it and adds what it did with
	each patch.

	Every event has `kind` and `time` (epoch ms); the other fields are null where they do not apply:

	- `rebuild-started`: `build` (rebuilds since the watch started), `changedFiles`.
	- `output-line`: `build`, `line`, one per line the build printed (compiler errors are `file:line:column: CODE: text`).
	- `build-failed`: `build`.
	- `build-ok`: `build`, and `revision` in live mode.
	- `patch-published`: `build`, `revision`, `reloadReasons` (empty unless the edit needs a reload).
	- `patch-applied` (live host): `revision` now running.
	- `patch-rejected` (live host): `revision` refused, `message` why; the app keeps the revision it ran.
	- `reload`: `revision`, `message`; the watcher restarting the app, or the live host reloading its module.
	- `timing` (only under `HAXEON_WATCH_TIMINGS=1`): `message`, the point an edit's rebuild reached (`mark`).

	The file is emptied when the watch starts, and moved to `<file>.1` once it passes `MAX_BYTES`. Each write is one
	append of whole lines, so the watcher and the live host can both write it. A build's `output-line` events are
	appended in batches (`WatchEventLines`); every other event is its own append.
 **/
class WatchEvents {
	public static inline final ENVIRONMENT = "HAXEON_WATCH_EVENTS";
	public static inline final MAX_BYTES = 4 * 1024 * 1024;

	public static function pathFor(output:String):String
		return output + ".watch-events.jsonl";

	/** The events file of the watch this process runs under, or null outside one. */
	public static function current():Null<String> {
		var path = Environment.variable(ENVIRONMENT);
		return path == null || path.isEmpty() ? null : path;
	}

	/** Whether timing events are enabled (`HAXEON_WATCH_TIMINGS=1`), checked before measuring or formatting on the hot path. */
	public static function timingsEnabled():Bool
		return Environment.variable("HAXEON_WATCH_TIMINGS") == "1";

	/** A `timing` event naming a point an edit's rebuild reached, when HAXEON_WATCH_TIMINGS=1 (for timing a live edit's stages). */
	public static function mark(label:String):Void {
		if (timingsEnabled())
			emit(current(), "timing", null, null, null, null, null, label);
	}

	/** Starts the file empty, for a new watch. */
	public static function reset(path:String):Void {
		try
			HostFiles.writeText(path, "")
		catch (error:Exception)
			Console.writeError('haxeon: could not start $path: ${error}\n');
	}

	public static function emit(path:Null<String>, kind:String, ?build:Int, ?revision:Int, ?line:String,
			?changedFiles:Array<String>,
			?reloadReasons:Array<String>, ?message:String):Void {
		if (path != null)
			append(path, encode(kind, build, revision, line, changedFiles, reloadReasons, message));
	}

	/** One event as its line of the file, newline included. */
	public static function encode(kind:String, ?build:Int, ?revision:Int, ?line:String, ?changedFiles:Array<String>,
			?reloadReasons:Array<String>,
			?message:String):String {
		var out = JsonText.writer().beginObject();
		out.name("kind").string(kind).name("time").float(Math.ffloor(Clock.unixTime() * 1000.0)).name("build");
		number(out, build);
		out.name("revision");
		number(out, revision);
		out.name("line").string(line).name("changedFiles").strings(changedFiles);
		out.name("reloadReasons").strings(reloadReasons).name("message").string(message);
		return out.endObject().toString() + "\n";
	}

	static function number(out:JsonWriter, value:Null<Int>):Void {
		if (value == null)
			out.nil();
		else
			out.int(value);
	}

	/** Appends whole event lines in one open, write and close. A failure is swallowed: the events file never breaks a build. */
	public static function append(path:String, text:String):Void {
		try {
			HostFiles.appendText(path, text);
		} catch (_:Exception) {}
	}
}
