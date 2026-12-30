import std.bytes.Bytes;
import std.fs.FileHandle;
import std.fs.Files;
import std.fs.MemoryFileSystem;
import std.fs.MemoryFileSystem.MemoryFileSystemObserver;
import std.fs.Metadata;

/** std.fs for the checks below, which treat a failure as exceptional. */
class HostFiles {
	public static function exists(path:String):Bool
		return Files.metadata(path).isOk();

	public static function isDirectory(path:String):Bool
		return switch Files.metadata(path) {
			case Ok(metadata): metadata.isDirectory();
			case Err(_): false;
		}

	public static function fullPath(path:String):String
		return Files.absolute(path).unwrap().toString();

	public static function createDirectory(path:String):Void
		Files.createDirectory(path).unwrap();

	public static function readDirectory(path:String):Array<String>
		return [for (entry in Files.list(path).unwrap()) entry.name];

	public static function deleteFile(path:String):Void {
		if (isDirectory(path))
			throw Exception("not a file: " + path);
		Files.delete(path).unwrap();
	}

	public static function deleteDirectory(path:String):Void {
		if (!isDirectory(path))
			throw Exception("not a directory: " + path);
		Files.delete(path).unwrap();
	}

	public static function rename(path:String, target:String):Void
		Files.rename(path, target).unwrap();

	public static function readText(path:String):String
		return Files.readText(path).unwrap();

	public static function readBytes(path:String):Bytes
		return Files.read(path).unwrap();

	public static function writeText(path:String, text:String):Void
		Files.writeText(path, text).unwrap();

	public static function writeBytes(path:String, bytes:Bytes):Void
		Files.write(path, bytes).unwrap();
}

// A session-only in-memory filesystem behind std.fs, which std.fs.MemoryFileSystem opens to a host that keeps the files.
function host():Int {
	return Files.workingDirectory().toString() == "/" && HostFiles.exists("/") && HostFiles.isDirectory("/") ? 0 : 1;
}

/** Whether the working directory could be set to `path`. */
function enter(path:String):Bool
	return Files.setWorkingDirectory(std.fs.Path.of(path)).isOk();

function files():Int {
	HostFiles.createDirectory("projects/demo/assets");
	if (!HostFiles.isDirectory("/projects/demo")
		|| HostFiles.fullPath("projects//demo/./assets/../") != "/projects/demo")
		return 2;
	HostFiles.writeText("/projects/demo/scene.json", "{\"a\":1}");
	Files.appendText("/projects/demo/scene.json", ",more").unwrap();
	if (HostFiles.readText("projects/demo/scene.json") != "{\"a\":1},more"
		|| !HostFiles.exists("/projects/demo/scene.json"))
		return 3;
	var bytes = Bytes.alloc(3);
	bytes.set(0, 0);
	bytes.set(1, 255);
	bytes.set(2, 42);
	HostFiles.writeBytes("/projects/demo/assets/blob.bin", bytes);
	bytes.set(2, 7);
	var loaded = HostFiles.readBytes("/projects/demo/assets/blob.bin");
	if (loaded.length != 3 || loaded.get(1) != 255 || loaded.get(2) != 42)
		return 4;
	var names = HostFiles.readDirectory("/projects/demo");
	if (names.length != 2 || names[0] != "assets" || names[1] != "scene.json")
		return 5;
	// A directory that is not there throws, as on the native targets.
	var missingListing = false;
	try
		HostFiles.readDirectory("/missing")
	catch (_:Exception)
		missingListing = true;
	if (!missingListing)
		return 5;
	var metadata = metadataOf("/projects/demo/scene.json");
	if (metadata == null || metadata.size != 12 || metadata.modified <= 0 || metadataOf("/missing") != null)
		return 6;
	HostFiles.writeText("/projects/demo/scene.json", "x");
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
	switch Files.readText("/missing.txt") {
		case Err(NotFound): missingRead = true;
		default:
	}
	switch Files.writeText("/no/such/dir/file.txt", "x") {
		case Err(NotFound): missingParent = true;
		default:
	}
	try
		HostFiles.writeText("/projects", "x")
	catch (_:Exception)
		directoryWrite = true;
	try
		HostFiles.readText("/projects/demo/assets/blob.bin")
	catch (_:Exception)
		textBinary = true;
	if (!missingRead || !missingParent || !directoryWrite || !textBinary)
		return 8;
	// A delete that cannot happen throws: a directory with entries, or a path with nothing there.
	HostFiles.createDirectory("/a/b");
	var nonEmpty = false, missingDirectory = false, missingFile = false;
	try
		HostFiles.deleteDirectory("/a")
	catch (_:Exception)
		nonEmpty = true;
	if (!nonEmpty || !HostFiles.isDirectory("/a/b"))
		return 9;
	HostFiles.deleteDirectory("/a/b");
	HostFiles.deleteDirectory("/a");
	try
		HostFiles.deleteDirectory("/a")
	catch (_:Exception)
		missingDirectory = true;
	try
		HostFiles.deleteFile("/a")
	catch (_:Exception)
		missingFile = true;
	if (!missingDirectory || !missingFile || HostFiles.exists("/a"))
		return 10;
	return 0;
}

function moves():Int {
	HostFiles.rename("/projects/demo", "/projects/renamed");
	if (HostFiles.exists("/projects/demo")
		|| HostFiles.readText("/projects/renamed/scene.json") != "x"
		|| HostFiles.readBytes("/projects/renamed/assets/blob.bin").get(2) != 42)
		return 16;
	var rejected = false;
	try
		HostFiles.rename("/projects/renamed", "/projects/renamed/inside")
	catch (_:Exception)
		rejected = true;
	if (!rejected)
		return 17;
	HostFiles.rename("/projects/renamed/scene.json", "/projects/scene.json");
	if (HostFiles.exists("/projects/renamed/scene.json"))
		return 17;
	if (!enter("/projects")
		|| Files.workingDirectory().toString() != "/projects"
		|| HostFiles.readText("scene.json") != "x"
		|| enter("/missing"))
		return 18;
	enter("/");
	HostFiles.deleteFile("/projects/scene.json");
	HostFiles.deleteFile("/projects/renamed/assets/blob.bin");
	HostFiles.deleteDirectory("/projects/renamed/assets");
	HostFiles.deleteDirectory("/projects/renamed");
	if (HostFiles.exists("/projects/renamed") || HostFiles.readDirectory("/projects").length != 0)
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
	return written && refused && orphan && HostFiles.readText("/settings.json") == "two" ? 0 : 32;
}

function numbers():Int {
	var huge = std.Int64.fromFloat(1e300),
		tiny = std.Int64.fromFloat(-1e300),
		nan = std.Int64.fromFloat(Math.NaN);
	var min = std.Int64.make(-2147483647 - 1, 0);
	return std.Int64.compare(huge, min) == 0 && std.Int64.compare(tiny, min) == 0
		&& std.Int64.compare(nan, min) == 0 ? 0 : 64;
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
	enter("/seen");
	HostFiles.writeText("s.txt", "s");
	MemoryFileSystem.saveBytes("m.txt", Bytes.ofString("m"));
	var resolved = MemoryFileSystem.normalize("m.txt");
	enter("/");
	if (resolved != "/seen/m.txt" || Files.readText("/seen/m.txt").unwrap() != "m")
		return 125;
	HostFiles.rename("/seen/s.txt", "/seen/in/s.txt");
	Files.rename("/seen/in", "/seen/out").unwrap();
	HostFiles.deleteFile("/seen/out/s.txt");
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
