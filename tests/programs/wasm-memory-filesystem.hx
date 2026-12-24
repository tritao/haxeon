import haxe.io.Bytes;
import std.fs.FileHandle;
import std.fs.Files;
import std.fs.MemoryFileSystem;
import std.fs.MemoryFileSystem.MemoryFileSystemObserver;
import std.fs.Metadata;
import sys.FileSystem;
import sys.io.File;

// The Wasm host shims: an empty environment, a "Web" system, and a session-only in-memory
// filesystem behind std.fs, sys.io.File, sys.FileSystem and the Sys path calls, which
// std.fs.MemoryFileSystem opens to a host that keeps the files.
function host():Int {
	#if wasmgc
	if (Sys.args().length != 0)
		return 1;
	#end
	return Sys.getEnv("HOME") == null && Sys.getCwd() == "/" && Sys.systemName() == "Web" && Sys.executablePath() == ""
		&& FileSystem.exists("/")
		&& FileSystem.isDirectory("/") ? 0 : 1;
}

function files():Int {
	FileSystem.createDirectory("projects/demo/assets");
	if (!FileSystem.isDirectory("/projects/demo")
		|| FileSystem.fullPath("projects//demo/./assets/../") != "/projects/demo")
		return 2;
	File.saveContent("/projects/demo/scene.json", "{\"a\":1}");
	File.appendContent("/projects/demo/scene.json", ",more");
	if (File.getContent("projects/demo/scene.json") != "{\"a\":1},more"
		|| !FileSystem.exists("/projects/demo/scene.json"))
		return 3;
	var bytes = Bytes.alloc(3);
	bytes.set(0, 0);
	bytes.set(1, 255);
	bytes.set(2, 42);
	File.saveBytes("/projects/demo/assets/blob.bin", bytes);
	bytes.set(2, 7);
	var loaded = File.getBytes("/projects/demo/assets/blob.bin");
	if (loaded.length != 3 || loaded.get(1) != 255 || loaded.get(2) != 42)
		return 4;
	var names = FileSystem.readDirectory("/projects/demo");
	if (names.length != 2 || names[0] != "assets" || names[1] != "scene.json")
		return 5;
	// A directory that is not there throws, as on the native targets.
	var missingListing = false;
	try
		FileSystem.readDirectory("/missing")
	catch (_:Exception)
		missingListing = true;
	if (!missingListing)
		return 5;
	var metadata = metadataOf("/projects/demo/scene.json");
	if (metadata == null || metadata.size != 12 || metadata.modified <= 0 || metadataOf("/missing") != null)
		return 6;
	File.saveContent("/projects/demo/scene.json", "x");
	var rewritten = metadataOf("/projects/demo/scene.json");
	if (rewritten == null || rewritten.size != 1 || rewritten.modified <= metadata.modified)
		return 7;
	return 0;
}

function failures():Int {
	var missingRead = false,
		missingParent = false,
		directoryWrite = false,
		textBinary = false;
	try
		File.getContent("/missing.txt")
	catch (error:Exception)
		missingRead = error.message == 'Could not read "/missing.txt": not found';
	try
		File.saveContent("/no/such/dir/file.txt", "x")
	catch (error:Exception)
		missingParent = error.message == 'Could not write "/no/such/dir/file.txt": not found';
	try
		File.saveContent("/projects", "x")
	catch (_:Exception)
		directoryWrite = true;
	try
		File.getContent("/projects/demo/assets/blob.bin")
	catch (_:Exception)
		textBinary = true;
	if (!missingRead || !missingParent || !directoryWrite || !textBinary)
		return 8;
	// A delete that cannot happen throws: a directory with entries, or a path with nothing there.
	FileSystem.createDirectory("/a/b");
	var nonEmpty = false, missingDirectory = false, missingFile = false;
	try
		FileSystem.deleteDirectory("/a")
	catch (_:Exception)
		nonEmpty = true;
	if (!nonEmpty || !FileSystem.isDirectory("/a/b"))
		return 9;
	FileSystem.deleteDirectory("/a/b");
	FileSystem.deleteDirectory("/a");
	try
		FileSystem.deleteDirectory("/a")
	catch (_:Exception)
		missingDirectory = true;
	try
		FileSystem.deleteFile("/a")
	catch (_:Exception)
		missingFile = true;
	if (!missingDirectory || !missingFile || FileSystem.exists("/a"))
		return 10;
	return 0;
}

function moves():Int {
	FileSystem.rename("/projects/demo", "/projects/renamed");
	if (FileSystem.exists("/projects/demo")
		|| File.getContent("/projects/renamed/scene.json") != "x"
		|| File.getBytes("/projects/renamed/assets/blob.bin").get(2) != 42)
		return 16;
	var rejected = false;
	try
		FileSystem.rename("/projects/renamed", "/projects/renamed/inside")
	catch (_:Exception)
		rejected = true;
	if (!rejected)
		return 17;
	FileSystem.rename("/projects/renamed/scene.json", "/projects/scene.json");
	if (FileSystem.exists("/projects/renamed/scene.json"))
		return 17;
	if (!Sys.setCwd("/projects")
		|| Sys.getCwd() != "/projects/"
		|| File.getContent("scene.json") != "x"
		|| Sys.setCwd("/missing"))
		return 18;
	Sys.setCwd("/");
	FileSystem.deleteFile("/projects/scene.json");
	FileSystem.deleteFile("/projects/renamed/assets/blob.bin");
	FileSystem.deleteDirectory("/projects/renamed/assets");
	FileSystem.deleteDirectory("/projects/renamed");
	if (FileSystem.exists("/projects/renamed") || FileSystem.readDirectory("/projects").length != 0)
		return 19;
	return 0;
}

function metadataOf(path:String):Null<Metadata>
	return switch Files.metadata(path) {
		case Ok(found): found;
		case Err(_): null;
	};

function atomic():Int {
	var written = Files.writeAtomic("/settings.json", Bytes.ofString("one")).isOk()
		&& Files.writeAtomic("/settings.json", Bytes.ofString("two")).isOk();
	var refused = Files.create("/settings.json", Bytes.ofString("three")).isErr(),
		orphan = Files.writeAtomic("/missing/settings.json", Bytes.ofString("x")).isErr();
	return written && refused && orphan && File.getContent("/settings.json") == "two" ? 0 : 32;
}

function numbers():Int {
	var huge = haxe.Int64.fromFloat(1e300),
		tiny = haxe.Int64.fromFloat(-1e300),
		nan = haxe.Int64.fromFloat(Math.NaN);
	var min = haxe.Int64.make(-2147483647 - 1, 0);
	return haxe.Int64.compare(huge, min) == 0 && haxe.Int64.compare(tiny, min) == 0
		&& haxe.Int64.compare(nan, min) == 0 ? 0 : 64;
}

/** Notes each change as one line, and checks that the store already shows it. */
class Recorder implements MemoryFileSystemObserver {
	public final notes:Array<String> = [];
	public var stale = false;

	public function new() {}

	public function directoryCreated(path:String):Void {
		stale = stale || !MemoryFileSystem.isDirectory(path);
		notes.push('mkdir $path');
	}

	public function fileWritten(path:String, content:Bytes):Void {
		stale = stale || MemoryFileSystem.getBytes(path).compare(content) != 0;
		notes.push('write $path ${content.toString()}');
	}

	public function removed(path:String):Void {
		stale = stale || MemoryFileSystem.exists(path);
		notes.push('remove $path');
	}

	public function renamed(path:String, newPath:String):Void {
		stale = stale || MemoryFileSystem.exists(path) || !MemoryFileSystem.exists(newPath);
		notes.push('rename $path $newPath');
	}

	/** Whether exactly `expected` was noted since the last call, each change already made when it was told. */
	public function saw(expected:Array<String>):Bool {
		var same = !stale && notes.join("\n") == expected.join("\n");
		notes.truncate(0);
		return same;
	}
}

function throws(action:() -> Void):Bool {
	try
		action()
	catch (_:Exception)
		return true;
	return false;
}

/** Each operation of std.fs.MemoryFileSystem itself, with its refusals, and what the observer is told of it. */
function direct():Int {
	if (MemoryFileSystem.observer != null)
		return 101;
	// Filled before anyone observes: not told.
	if (!MemoryFileSystem.createDirectory("/kept"))
		return 102;
	var recorder = new Recorder();
	MemoryFileSystem.observer = recorder;
	if (MemoryFileSystem.observer != recorder || !recorder.saw([]))
		return 103;
	if (MemoryFileSystem.normalize("kept//./x/../y/") != "/kept/y"
		|| MemoryFileSystem.normalize("/../..") != "/"
		|| MemoryFileSystem.normalize("") != "/")
		return 104;
	if (!MemoryFileSystem.createDirectory("kept//b/")
		|| MemoryFileSystem.createDirectory("/kept/b")
		|| MemoryFileSystem.createDirectory("/none/b")
		|| !recorder.saw(["mkdir /kept/b"]))
		return 105;

	var content = Bytes.ofString("one");
	MemoryFileSystem.saveBytes("kept/./a.txt", content);
	content.set(0, 0);
	var loaded = MemoryFileSystem.getBytes("/kept/a.txt");
	loaded.set(0, 0);
	if (MemoryFileSystem.getBytes("/kept/a.txt").toString() != "one")
		return 106;
	MemoryFileSystem.saveBytes("/kept/a.txt", Bytes.ofString("two"));
	if (!recorder.saw(["write /kept/a.txt one", "write /kept/a.txt two"]))
		return 107;
	if (!throws(() -> MemoryFileSystem.saveBytes("/kept", Bytes.ofString("x")))
		|| !throws(() -> MemoryFileSystem.saveBytes("/none/a.txt", Bytes.ofString("x")))
		|| !throws(() -> _ = MemoryFileSystem.getBytes("/none"))
		|| !throws(() -> _ = MemoryFileSystem.getBytes("/kept")))
		return 108;

	if (!MemoryFileSystem.exists("/kept/a.txt")
		|| MemoryFileSystem.isDirectory("/kept/a.txt")
		|| !MemoryFileSystem.isDirectory("/kept/b")
		|| MemoryFileSystem.exists("/none"))
		return 109;
	var names = MemoryFileSystem.readDirectory("/kept");
	if (names == null || names.join(",") != "a.txt,b"
		|| MemoryFileSystem.readDirectory("/kept/a.txt") != null
		|| MemoryFileSystem.readDirectory("/none") != null)
		return 110;
	if (!recorder.saw([]))
		return 111;

	// A tree moves in one call; a file replaces a file; the refusals and a move to the same path tell nothing.
	MemoryFileSystem.saveBytes("/kept/b/c.txt", Bytes.ofString("deep"));
	if (!MemoryFileSystem.rename("/kept", "/moved")
		|| MemoryFileSystem.getBytes("/moved/b/c.txt").toString() != "deep"
		|| !MemoryFileSystem.rename("/moved/b/c.txt", "/moved/a.txt")
		|| MemoryFileSystem.getBytes("/moved/a.txt").toString() != "deep"
		|| !MemoryFileSystem.rename("/moved/a.txt", "/moved/./a.txt")
		|| MemoryFileSystem.rename("/moved", "/moved/b/inside")
		|| MemoryFileSystem.rename("/moved/a.txt", "/moved/b")
		|| MemoryFileSystem.rename("/none", "/other")
		|| MemoryFileSystem.rename("/moved/a.txt", "/none/a.txt"))
		return 112;
	if (!recorder.saw([
		"write /kept/b/c.txt deep",
		"rename /kept /moved",
		"rename /moved/b/c.txt /moved/a.txt"
	]))
		return 113;

	if (MemoryFileSystem.deleteDirectory("/moved")
		|| MemoryFileSystem.deleteDirectory("/")
		|| MemoryFileSystem.deleteDirectory("/moved/a.txt")
		|| MemoryFileSystem.deleteFile("/moved/b")
		|| MemoryFileSystem.deleteFile("/none")
		|| !MemoryFileSystem.deleteFile("/moved/a.txt")
		|| !MemoryFileSystem.deleteDirectory("/moved/b")
		|| !MemoryFileSystem.deleteDirectory("/moved"))
		return 114;
	if (!recorder.saw(["remove /moved/a.txt", "remove /moved/b", "remove /moved"]))
		return 115;
	MemoryFileSystem.observer = null;
	return 0;
}

/** The same store and observer through Files, FileHandle, sys and the working directory. */
function observed():Int {
	var recorder = new Recorder();
	MemoryFileSystem.observer = recorder;
	Files.createDirectory("/seen/in").unwrap();
	Files.writeText("/seen/a.txt", "a").unwrap();
	Files.appendText("/seen/a.txt", "b").unwrap();
	Files.writeAtomicText("/seen/a.txt", "c").unwrap();
	if (Files.create("/seen/a.txt", Bytes.ofString("x")).isOk())
		return 121;
	if (!recorder.saw([
		"mkdir /seen",
		"mkdir /seen/in",
		"write /seen/a.txt a",
		"write /seen/a.txt ab",
		"write /seen/a.txt c"
	]))
		return 122;

	var handle = FileHandle.open("/seen/h.txt", Write).unwrap();
	handle.write(Bytes.ofString("hello")).unwrap();
	handle.write(Bytes.ofString("!")).unwrap();
	handle.setLength(4).unwrap();
	handle.close().unwrap();
	if (MemoryFileSystem.getBytes("/seen/h.txt").toString() != "hell")
		return 123;
	if (!recorder.saw([
		"write /seen/h.txt ",
		"write /seen/h.txt hello",
		"write /seen/h.txt hello!",
		"write /seen/h.txt hell"
	]))
		return 124;

	// The working directory resolves the public API's relative paths too.
	Sys.setCwd("/seen");
	File.saveContent("s.txt", "s");
	MemoryFileSystem.saveBytes("m.txt", Bytes.ofString("m"));
	var resolved = MemoryFileSystem.normalize("m.txt");
	Sys.setCwd("/");
	if (resolved != "/seen/m.txt" || Files.readText("/seen/m.txt").unwrap() != "m")
		return 125;
	FileSystem.rename("/seen/s.txt", "/seen/in/s.txt");
	Files.rename("/seen/in", "/seen/out").unwrap();
	FileSystem.deleteFile("/seen/out/s.txt");
	Files.delete("/seen/out").unwrap();
	if (!recorder.saw([
		"write /seen/s.txt s",
		"write /seen/m.txt m",
		"rename /seen/s.txt /seen/in/s.txt",
		"rename /seen/in /seen/out",
		"remove /seen/out/s.txt",
		"remove /seen/out"
	]))
		return 126;

	// The last observer set is the only one told, and none once it is null.
	var second = new Recorder();
	MemoryFileSystem.observer = second;
	Files.delete("/seen/a.txt").unwrap();
	if (!recorder.saw([]) || !second.saw(["remove /seen/a.txt"]))
		return 127;
	MemoryFileSystem.observer = null;
	Files.removeTree("/seen").unwrap();
	return second.saw([]) && !MemoryFileSystem.exists("/seen") ? 0 : 128;
}

function main():Int {
	for (check in [direct, observed]) {
		var failed = check();
		if (failed != 0)
			return failed;
	}
	var result = host() | files() | failures() | moves() | atomic() | numbers();
	return result == 0 ? 42 : result;
}
