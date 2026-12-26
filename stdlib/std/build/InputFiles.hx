package std.build;

import std.bytes.Bytes;
import std.crypto.Sha256;
import std.fs.FileObservation;
import std.fs.FileObservation.FileObserver;
import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.json.JsonValue;
#if !wasm
import std.process.Environment;
#end
import std.thread.Mutex;

/**
 * The files a program reads while it runs, for caches whose entries are only valid while those files are unchanged.
 *
 * `sys.io.File`, `sys.FileSystem` and `std.fs` tell `std.fs.FileObservation` what they read, which hands it to this module once
 * a program uses it, so every read and query a program makes through the standard library is noted, with no call site to forget: a file's bytes (or text), that a path exists or is a directory, a directory's
 * listing, and that a path was missing (creating it later changes the answer). Nothing is noted unless the program was
 * started with `--record-inputs=FILE`, so a build tool or the compiler pays one boolean test, and only a program that uses this
 * module takes in what recording needs. Files the program writes are its output, not its input, and are left out, as are the
 * kernel's own cache directory (`ignorePrefix`) and `/proc`, `/sys` and `/dev`. Native code that opens a file itself is not seen;
 * CadKit's STEP import reads the file in Haxe first, which is.
 *
 * `save` writes the list as JSON, `[path, kind, digest]` per entry, and `unchanged` asks the same questions again.
 */
class InputFiles {
	/** The argument that turns recording on, from the first instruction of the program: `--record-inputs=FILE`. */
	public static inline final FLAG = FileObservation.FLAG;

	// No initializer: reads happen during other classes' static initialization, which may run before this class's.
	/** Whether this run records, once the first use decided it; null until then. */
	static var state:Null<RecordingState>;

	/** Whether this run records its reads: the program was started with the flag. Decided on first use, whenever that is. */
	public static function isRecording():Bool
		return current() != null;

	/** What this run records, or null when it does not record (any more). */
	static function current():Null<Recording> {
		#if wasm
		// A Wasm module has no command line to carry the flag, so it never records.
		return null;
		#else
		var decided = state;
		return switch decided == null ? decide() : decided {
			case Active(recording): recording;
			case Stopped: null;
		}
		#end
	}

	#if !wasm
	/** Decides on first use whether this run records, and starts recording if it does. */
	static function decide():RecordingState {
		if (!FileObservation.isRecording()) {
			state = Stopped;
			return Stopped;
		}
		var target:Null<String> = null;
		for (argument in Environment.arguments())
			if (argument.startsWith(FLAG))
				target = argument.removePrefix(FLAG);
		var started = Active(Recording(target));
		state = started;
		// What the program noted before it first used this module is noted now, in order.
		FileObservation.install(InputRecorder());
		return started;
	}
	#end

	/** The program's arguments without the recording flag. */
	public static function arguments():Array<String> {
		#if wasmgc
		return [];
		#elseif wasm
		var raw = [for (index in 0...runtime.wasm.HaxeonHost.argument_count()) runtime.wasm.HaxeonHost.argument(index)];
		return [for (argument in raw) if (!argument.startsWith(FLAG)) argument];
		#else
		return [for (argument in Environment.arguments()) if (!argument.startsWith(FLAG)) argument];
		#end
	}

	/**
	 * A cache's own directory is not an input: nothing below `prefix` (a directory) is, nor the directory itself or the ones
	 * above it, which the cache creates when it first writes (a query about whether they exist must not make an output stale).
	 */
	public static function ignorePrefix(prefix:String):Void {
		var recording = current();
		if (recording == null)
			return;
		var full = absolute(prefix, Files.workingDirectory().toString());
		recording.lock.acquire();
		recording.ignored.push(full + "/");
		var parts = full.split("/");
		while (parts.length > 1) {
			recording.ignoredExact.set(parts.join("/"), true);
			parts.pop();
		}
		recording.ignoredExact.set("/", true);
		recording.lock.release();
	}

	/** One file that is not an input: the document a runner hands the program, already part of the cache's key. */
	public static function ignoreFile(path:String):Void {
		var recording = current();
		if (recording != null) {
			var full = absolute(path, Files.workingDirectory().toString());
			recording.lock.acquire();
			recording.ignored.push(full);
			recording.lock.release();
		}
	}

	/** `path`, from `directory` when it is relative, without `.`, `..` or repeated separators, so that one file has one name. */
	internal static function absolute(path:String, directory:String):String {
		var parsed = Path.of(path);
		var combined = parsed.isAbsolute() ? parsed.toString() : Path.of(directory).join(parsed).toString();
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

	internal static function bytesRead(path:String, bytes:Bytes):Void
		note(path, "bytes", digest(bytes));

	internal static function textRead(path:String, text:String):Void
		note(path, "text", digest(Bytes.ofString(text)));

	/** A read that failed: the file is missing (or unreadable) now, and appearing later must invalidate. */
	internal static function readFailed(path:String):Void {
		note(path, "bytes", "missing");
		note(path, "text", "missing");
	}

	internal static function existsQuery(path:String, result:Bool):Void
		note(path, "exists", result ? "1" : "0");

	internal static function directoryQuery(path:String, result:Bool):Void
		note(path, "directory", result ? "1" : "0");

	internal static function listingRead(path:String, names:Array<String>):Void {
		var sorted = names.copy();
		sorted.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
		note(path, "listing", digest(Bytes.ofString(sorted.join("\n"))));
	}

	internal static function listingFailed(path:String):Void
		note(path, "listing", "missing");

	/** The program wrote `path`: whatever it reads there afterwards, or before, is its own output. */
	internal static function wrote(path:String):Void {
		var recording = current();
		if (recording != null) {
			recording.lock.acquire();
			recording.written.set(path, true);
			recording.lock.release();
		}
	}

	/** The list of everything noted and not written, as JSON. */
	public static function report():String {
		var list:Array<JsonValue> = [], recording = current();
		if (recording != null) {
			recording.lock.acquire();
			for (entry in recording.entries)
				if (!recording.written.exists(entry[0]))
					list.push(List([Text(entry[0]), Text(entry[1]), Text(entry[2])]));
			recording.lock.release();
		}
		return Json.print(List(list));
	}

	/** Writes the list to the file the flag named (nothing when this run is not recording). Call it last. */
	public static function save():Void {
		var recording = current();
		if (recording == null)
			return;
		var path = recording.target;
		if (path == null)
			return;
		var text = report();
		state = Stopped;
		Files.writeText(path, text).unwrap();
	}

	/** Whether every noted file still answers as it did. Any doubt (an unreadable list) is a no. */
	public static function unchanged(text:String):Bool {
		var list = switch Json.parse(text) {
			case Ok(List(items)): items;
			case _: return false;
		}
		for (item in list) {
			switch item {
				case List([Text(path), Text(kind), Text(expected)]):
					if (answer(path, kind) != expected)
						return false;
				case _:
					return false;
			}
		}
		return true;
	}

	static function answer(path:String, kind:String):String {
		return switch kind {
			case "bytes":
				switch Files.metadata(path) {
					case Ok(meta) if (!meta.isDirectory()):
						switch Files.read(path) {
							case Ok(bytes): digest(bytes);
							case Err(_): "unreadable";
						}
					case _: "missing";
				}
			case "text":
				switch Files.metadata(path) {
					case Ok(meta) if (!meta.isDirectory()):
						switch Files.readText(path) {
							case Ok(content): digest(Bytes.ofString(content));
							case Err(_): "unreadable";
						}
					case _: "missing";
				}
			case "exists":
				switch Files.metadata(path) {
					case Ok(_): "1";
					case Err(_): "0";
				}
			case "directory":
				switch Files.metadata(path) {
					case Ok(meta) if (meta.isDirectory()): "1";
					case _: "0";
				}
			case "listing":
				switch Files.metadata(path) {
					case Ok(meta) if (meta.isDirectory()):
						switch Files.list(path) {
							case Ok(entries):
								var names = [for (entry in entries) entry.name];
								names.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
								digest(Bytes.ofString(names.join("\n")));
							case Err(_): "unreadable";
						}
					case _: "missing";
				}
			default: "unknown kind";
		}
	}

	/** Notes the answer of `kind` about `full`, an absolute path (`absolute`). */
	static function note(full:String, kind:String, answer:String):Void {
		var recording = current();
		if (recording == null)
			return;
		recording.lock.acquire();
		var key = kind + "\n" + full;
		if (!recording.ignores(full) && !recording.noted.exists(key)) {
			recording.noted.set(key, true);
			recording.entries.push([full, kind, answer]);
		}
		recording.lock.release();
	}

	static function digest(bytes:Bytes):String
		return Sha256.digest(bytes).toHex();
}

/** Whether `InputFiles` records: decided on its first use, and stopped once it saved. */
private enum RecordingState {
	Active(recording:Recording);
	Stopped;
}

/** What a recording run noted so far, and what it leaves out. */
private class Recording {
	/** The file the flag named, which `InputFiles.save` writes. */
	public final target:Null<String>;

	public final entries:Array<Array<String>> = [];
	public final noted:Map<String, Bool> = [];
	public final written:Map<String, Bool> = [];
	public final ignored:Array<String> = ["/proc/", "/sys/", "/dev/"];
	public final ignoredExact:Map<String, Bool> = [];

	/** Generators read and write files from several threads; the lists above are shared. */
	public final lock = Mutex();

	public function new(target:Null<String>) {
		this.target = target;
	}

	/** Whether recording leaves `full` out, with the lock held. */
	public function ignores(full:String):Bool {
		if (ignoredExact.exists(full))
			return true;
		for (prefix in ignored)
			if (full.startsWith(prefix))
				return true;
		return false;
	}
}

/** Takes what `std.fs.FileObservation` notes, once a program uses `InputFiles`. */
private class InputRecorder implements FileObserver {
	public function new() {}

	public function absolute(path:String, directory:String):String
		return InputFiles.absolute(path, directory);

	public function bytesRead(path:String, bytes:Bytes):Void
		InputFiles.bytesRead(path, bytes);

	public function textRead(path:String, text:String):Void
		InputFiles.textRead(path, text);

	public function readFailed(path:String):Void
		InputFiles.readFailed(path);

	public function existsQuery(path:String, result:Bool):Void
		InputFiles.existsQuery(path, result);

	public function directoryQuery(path:String, result:Bool):Void
		InputFiles.directoryQuery(path, result);

	public function listingRead(path:String, names:Array<String>):Void
		InputFiles.listingRead(path, names);

	public function listingFailed(path:String):Void
		InputFiles.listingFailed(path);

	public function wrote(path:String):Void
		InputFiles.wrote(path);
}
