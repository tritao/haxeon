package std.build;

import haxe.Json;
import haxe.crypto.Sha256;
import haxe.io.Bytes;
import std.fs.FileObservation;
import std.fs.FileObservation.FileObserver;
import sys.FileSystem;
import sys.io.File;
import sys.thread.Mutex;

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

	// No initializers: reads happen during other classes' static initialization, which may run before this class's.
	static var resolved:Bool;
	static var on:Bool;
	static var target:Null<String>;
	static var entries:Null<Array<Array<String>>>;
	static var noted:Null<Map<String, Bool>>;
	static var written:Null<Map<String, Bool>>;
	static var ignored:Null<Array<String>>;
	static var ignoredExact:Null<Map<String, Bool>>;
	// Generators read and write files from several threads; the lists above are shared.
	static var lock:Null<Mutex>;

	/** Whether this run records its reads: the program was started with the flag. Decided on first use, whenever that is. */
	public static function isRecording():Bool {
		#if wasm
		// A Wasm module has no command line to carry the flag, so it never records.
		return false;
		#else
		if (!resolved) {
			resolved = true;
			if (FileObservation.isRecording()) {
				for (argument in Sys.args())
					if (StringTools.startsWith(argument, FLAG))
						target = argument.substr(FLAG.length);
				on = true;
				entries = [];
				noted = [];
				written = [];
				ignored = ["/proc/", "/sys/", "/dev/"];
				ignoredExact = [];
				lock = new Mutex();
				// What the program noted before it first used this module is noted now, in order.
				FileObservation.install(new InputRecorder());
			}
		}
		return on;
		#end
	}

	/** The program's arguments without the recording flag. */
	public static function arguments():Array<String>
		return [for (argument in Sys.args()) if (!StringTools.startsWith(argument, FLAG)) argument];

	/**
	 * A cache's own directory is not an input: nothing below `prefix` (a directory) is, nor the directory itself or the ones
	 * above it, which the cache creates when it first writes (a query about whether they exist must not make an output stale).
	 */
	public static function ignorePrefix(prefix:String):Void {
		if (!isRecording())
			return;
		var exact = ignoredExact;
		if (ignored == null || exact == null)
			return;
		var full = FileObservation.absolute(prefix);
		acquire();
		ignored.push(full + "/");
		var parts = full.split("/");
		while (parts.length > 1) {
			exact.set(parts.join("/"), true);
			parts.pop();
		}
		exact.set("/", true);
		release();
	}

	/** One file that is not an input: the document a runner hands the program, already part of the cache's key. */
	public static function ignoreFile(path:String):Void {
		if (isRecording() && ignored != null) {
			var full = FileObservation.absolute(path);
			acquire();
			ignored.push(full);
			release();
		}
	}

	static function bytesRead(path:String, bytes:Bytes):Void
		note(path, "bytes", digest(bytes));

	static function textRead(path:String, text:String):Void
		note(path, "text", digest(Bytes.ofString(text)));

	/** A read that failed: the file is missing (or unreadable) now, and appearing later must invalidate. */
	static function readFailed(path:String):Void {
		note(path, "bytes", "missing");
		note(path, "text", "missing");
	}

	static function existsQuery(path:String, result:Bool):Void
		note(path, "exists", result ? "1" : "0");

	static function directoryQuery(path:String, result:Bool):Void
		note(path, "directory", result ? "1" : "0");

	static function listingRead(path:String, names:Array<String>):Void {
		var sorted = names.copy();
		sorted.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
		note(path, "listing", digest(Bytes.ofString(sorted.join("\n"))));
	}

	static function listingFailed(path:String):Void
		note(path, "listing", "missing");

	/** The program wrote `path`: whatever it reads there afterwards, or before, is its own output. */
	static function wrote(path:String):Void {
		if (isRecording() && written != null) {
			var full = path;
			acquire();
			written.set(full, true);
			release();
		}
	}

	/** The list of everything noted and not written, as JSON. */
	public static function report():String {
		var list:Array<Array<String>> = [];
		acquire();
		if (entries != null && written != null)
			for (entry in entries)
				if (!written.exists(entry[0]))
					list.push(entry);
		release();
		return Json.stringify(list);
	}

	/** Writes the list to the file the flag named (nothing when this run is not recording). Call it last. */
	public static function save():Void {
		if (!isRecording() || target == null)
			return;
		var text = report(), path:String = target;
		on = false;
		File.saveContent(path, text);
	}

	/** Whether every noted file still answers as it did. Any doubt (an unreadable list) is a no. */
	public static function unchanged(text:String):Bool {
		try {
			var list:Array<Array<String>> = Json.parse(text);
			for (entry in list)
				if (answer(entry[0], entry[1]) != entry[2])
					return false;
			return true;
		} catch (_:Dynamic) {
			return false;
		}
	}

	static function answer(path:String, kind:String):String {
		try {
			return switch kind {
				case "bytes": FileSystem.exists(path)
					&& !FileSystem.isDirectory(path) ? digest(File.getBytes(path)) : "missing";
				case "text": FileSystem.exists(path)
					&& !FileSystem.isDirectory(path) ? digest(Bytes.ofString(File.getContent(path))) : "missing";
				case "exists": FileSystem.exists(path) ? "1" : "0";
				case "directory": FileSystem.exists(path) && FileSystem.isDirectory(path) ? "1" : "0";
				case "listing":
					if (!FileSystem.exists(path) || !FileSystem.isDirectory(path)) "missing" else {
						var names = FileSystem.readDirectory(path);
						names.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
						digest(Bytes.ofString(names.join("\n")));
					}
				default: "unknown kind";
			}
		} catch (_:Dynamic) {
			return "unreadable";
		}
	}

	/** Notes the answer of `kind` about `full`, an absolute path (`FileObservation.absolute`). */
	static function note(full:String, kind:String, answer:String):Void {
		if (!isRecording() || ignored == null || noted == null || entries == null)
			return;
		acquire();
		var skip = ignoredAbsolute(full);
		var key = kind + "\n" + full;
		if (!skip && !noted.exists(key)) {
			noted.set(key, true);
			entries.push([full, kind, answer]);
		}
		release();
	}

	/** Whether recording leaves `full` out, with the lock held. */
	static function ignoredAbsolute(full:String):Bool {
		if (ignoredExact != null && ignoredExact.exists(full))
			return true;
		var prefixes = ignored;
		if (prefixes != null)
			for (prefix in prefixes)
				if (StringTools.startsWith(full, prefix))
					return true;
		return false;
	}

	static function acquire():Void {
		var mutex = lock;
		if (mutex != null)
			mutex.acquire();
	}

	static function release():Void {
		var mutex = lock;
		if (mutex != null)
			mutex.release();
	}

	static function digest(bytes:Bytes):String {
		var raw = Sha256.make(bytes), hex = new StringBuf();
		for (index in 0...raw.length)
			hex.add(StringTools.hex(raw.get(index), 2).toLowerCase());
		return hex.toString();
	}
}

/** Takes what `std.fs.FileObservation` notes, once a program uses `InputFiles`. */
@:access(std.build.InputFiles)
private class InputRecorder implements FileObserver {
	public function new() {}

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
