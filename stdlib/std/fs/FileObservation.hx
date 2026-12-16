package std.fs;

import haxe.io.Bytes;

/** What takes the notes: `std.build.InputFiles`'s recorder. Each path is absolute (`FileObservation.absolute`). */
interface FileObserver {
	/** The program read the file `path`, `bytes`. */
	function bytesRead(path:String, bytes:Bytes):Void;
	/** The program read the file `path` as text, `text`. */
	function textRead(path:String, text:String):Void;

	/** A read of `path` failed: the file is missing (or unreadable) now. */
	function readFailed(path:String):Void;

	/** The program asked whether `path` exists, `result`. */
	function existsQuery(path:String, result:Bool):Void;
	/** The program asked whether `path` is a directory, `result`. */
	function directoryQuery(path:String, result:Bool):Void;
	/** The program listed the directory `path`, `names`. */
	function listingRead(path:String, names:Array<String>):Void;
	/** A listing of `path` failed: it is missing (or unreadable) now. */
	function listingFailed(path:String):Void;
	/** The program wrote `path`: what it reads there is its own output. */
	function wrote(path:String):Void;
}

/**
 * Where `sys.io.File`, `sys.FileSystem` and `std.fs` tell what a program reads and writes by path, for `std.build.InputFiles`,
 * which records it for caches. Kept apart from the recorder so that a program that reads files does not take in what recording
 * needs (JSON, digests, a lock): an operation pays one test (`isRecording`) unless the program was started with the flag, and the
 * recorder is part of a program only when it uses `InputFiles`. It installs itself on first use (`install`); a note made before
 * that, such as a read during another class's static initialization, is kept and handed to it then. Each note's path is made
 * absolute when it is noted, so a later change of directory does not move it.
 */
class FileObservation {
	/** The argument that turns recording on, from the first instruction of the program: `--record-inputs=FILE`. */
	public static inline final FLAG = "--record-inputs=";

	// No initializers: reads happen during other classes' static initialization, which may run before this class's.
	/** Whether this run records, once decided; null until the first use decides it. */
	static var recording:Null<Bool>;
	static var observer:Null<FileObserver>;
	static var pending:Null<Array<FileObserver->Void>>;

	/** Whether this run records its reads: the program was started with the flag. Decided on first use, whenever that is. */
	public static function isRecording():Bool {
		#if wasm
		// A Wasm module has no command line to carry the flag, so it never records.
		return false;
		#else
		var decided = recording;
		if (decided != null)
			return decided;
		var flagged = false;
		for (argument in Sys.args())
			if (StringTools.startsWith(argument, FLAG))
				flagged = true;
		recording = flagged;
		return flagged;
		#end
	}

	/** Notes `FileObserver.bytesRead`, while this run records. */
	public static function bytesRead(path:String, bytes:Bytes):Void
		if (isRecording())
			{
			var full = absolute(path);
			note(observer -> observer.bytesRead(full, bytes));
		}

	/** Notes `FileObserver.textRead`, while this run records. */
	public static function textRead(path:String, text:String):Void
		if (isRecording())
			{
			var full = absolute(path);
			note(observer -> observer.textRead(full, text));
		}

	/** Notes `FileObserver.readFailed`, while this run records. */
	public static function readFailed(path:String):Void
		if (isRecording())
			{
			var full = absolute(path);
			note(observer -> observer.readFailed(full));
		}

	/** Notes `FileObserver.existsQuery`, while this run records. */
	public static function existsQuery(path:String, result:Bool):Void
		if (isRecording())
			{
			var full = absolute(path);
			note(observer -> observer.existsQuery(full, result));
		}

	/** Notes `FileObserver.directoryQuery`, while this run records. */
	public static function directoryQuery(path:String, result:Bool):Void
		if (isRecording())
			{
			var full = absolute(path);
			note(observer -> observer.directoryQuery(full, result));
		}

	/** Notes `FileObserver.listingRead`, while this run records. */
	public static function listingRead(path:String, names:Array<String>):Void
		if (isRecording())
			{
			var full = absolute(path);
			note(observer -> observer.listingRead(full, names));
		}

	/** Notes `FileObserver.listingFailed`, while this run records. */
	public static function listingFailed(path:String):Void
		if (isRecording())
			{
			var full = absolute(path);
			note(observer -> observer.listingFailed(full));
		}

	/** Notes `FileObserver.wrote`, while this run records. */
	public static function wrote(path:String):Void
		if (isRecording())
			{
			var full = absolute(path);
			note(observer -> observer.wrote(full));
		}

	/** Tells the recorder a note (`tell` tells it), or keeps it until one is installed. */
	static function note(@:escaping tell:FileObserver->Void):Void {
		var current = observer;
		if (current != null) {
			tell(current);
			return;
		}
		var kept = pending;
		if (kept == null)
			pending = kept = [];
		kept.push(tell);
	}

	/** Makes `recorder` take the notes, the ones kept so far first. */
	public static function install(recorder:FileObserver):Void {
		observer = recorder;
		var kept = pending;
		while (kept != null) {
			pending = null;
			for (tell in kept)
				tell(recorder);
			kept = pending;
		}
	}

	/** `path` absolute, without `.`, `..` or repeated separators, so that one file has one name. */
	public static function absolute(path:String):String {
		var parsed = Path.of(path);
		var combined = parsed.isAbsolute() ? parsed.toString() : Path.of(Sys.getCwd()).join(parsed).toString();
		var parts:Array<String> = [];
		var prefix = "/";
		var body = combined;
		if (combined.startsWith("//")) {
			prefix = "//";
			body = combined.slice(combined.indexAfter(combined.indexAfter(combined.startIndex())));
		} else if (!combined.startsWith("/")) {
			var slash = combined.find("/");
			if (slash != null) {
				var after = combined.indexAfter(slash);
				prefix = combined.slice(combined.startIndex(), after);
				body = combined.slice(after);
			} else {
				prefix = "";
			}
		}
		for (part in body.split("/")) {
			if (part == "" || part == ".")
				continue;
			if (part == "..") {
				if (parts.length > 0)
					parts.pop();
				continue;
			}
			parts.push(part);
		}
		return prefix + parts.join("/");
	}
}
