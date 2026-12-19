package std.fs;

import std.bytes.Bytes;
#if !wasm
import std.process.Environment;
#end

/** What takes the notes: `std.build.InputFiles`'s recorder. Each path is as `absolute` names it. */
interface FileObserver {
	/** `path`, written by a program whose current directory was `directory`, as the one absolute name of its file. */
	function absolute(path:String, directory:String):String;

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
 * that, such as a read during another class's static initialization, is kept and handed to it then. Each note keeps the directory
 * it was made in, so a later change of directory does not move it; only the recorder takes in what resolves a path against it.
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
		for (argument in Environment.arguments())
			if (argument.startsWith(FLAG))
				flagged = true;
		recording = flagged;
		return flagged;
		#end
	}

	/** Notes `FileObserver.bytesRead`, while this run records. */
	public static function bytesRead(path:String, bytes:Bytes):Void
		if (isRecording())
			note(path, (observer, full) -> observer.bytesRead(full, bytes));

	/** Notes `FileObserver.textRead`, while this run records. */
	public static function textRead(path:String, text:String):Void
		if (isRecording())
			note(path, (observer, full) -> observer.textRead(full, text));

	/** Notes `FileObserver.readFailed`, while this run records. */
	public static function readFailed(path:String):Void
		if (isRecording())
			note(path, (observer, full) -> observer.readFailed(full));

	/** Notes `FileObserver.existsQuery`, while this run records. */
	public static function existsQuery(path:String, result:Bool):Void
		if (isRecording())
			note(path, (observer, full) -> observer.existsQuery(full, result));

	/** Notes `FileObserver.directoryQuery`, while this run records. */
	public static function directoryQuery(path:String, result:Bool):Void
		if (isRecording())
			note(path, (observer, full) -> observer.directoryQuery(full, result));

	/** Notes `FileObserver.listingRead`, while this run records. */
	public static function listingRead(path:String, names:Array<String>):Void
		if (isRecording())
			note(path, (observer, full) -> observer.listingRead(full, names));

	/** Notes `FileObserver.listingFailed`, while this run records. */
	public static function listingFailed(path:String):Void
		if (isRecording())
			note(path, (observer, full) -> observer.listingFailed(full));

	/** Notes `FileObserver.wrote`, while this run records. */
	public static function wrote(path:String):Void
		if (isRecording())
			note(path, (observer, full) -> observer.wrote(full));

	#if !wasm
	@:hlNative("haxeon_runtime", "__sys_get_cwd")
	static extern function currentDirectory():String;
	#else
	static function currentDirectory():String
		return runtime.MemoryFileSystem.getCwd();
	#end

	/** Tells the recorder a note about `path` (`tell` tells it, given the path's absolute name), or keeps it until one is installed. */
	static function note(path:String, @:escaping tell:(FileObserver, String) -> Void):Void {
		var directory = currentDirectory(), current = observer;
		if (current != null) {
			tell(current, current.absolute(path, directory));
			return;
		}
		var kept = pending;
		if (kept == null)
			pending = kept = [];
		kept.push(recorder -> tell(recorder, recorder.absolute(path, directory)));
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
}
