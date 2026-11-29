import haxe.io.Bytes;
import std.fs.Files;
import std.fs.Metadata;
import sys.FileSystem;
import sys.io.File;

// The Wasm host shims: an empty environment, a "Web" system, and a session-only in-memory
// filesystem behind std.fs, sys.io.File, sys.FileSystem and the Sys path calls.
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
	catch (error:String)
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
	catch (error:String)
		missingRead = error == 'Could not read "/missing.txt": not found';
	try
		File.saveContent("/no/such/dir/file.txt", "x")
	catch (error:String)
		missingParent = error == 'Could not write "/no/such/dir/file.txt": not found';
	try
		File.saveContent("/projects", "x")
	catch (error:String)
		directoryWrite = true;
	try
		File.getContent("/projects/demo/assets/blob.bin")
	catch (error:String)
		textBinary = true;
	if (!missingRead || !missingParent || !directoryWrite || !textBinary)
		return 8;
	// A delete that cannot happen throws: a directory with entries, or a path with nothing there.
	FileSystem.createDirectory("/a/b");
	var nonEmpty = false, missingDirectory = false, missingFile = false;
	try
		FileSystem.deleteDirectory("/a")
	catch (error:String)
		nonEmpty = true;
	if (!nonEmpty || !FileSystem.isDirectory("/a/b"))
		return 9;
	FileSystem.deleteDirectory("/a/b");
	FileSystem.deleteDirectory("/a");
	try
		FileSystem.deleteDirectory("/a")
	catch (error:String)
		missingDirectory = true;
	try
		FileSystem.deleteFile("/a")
	catch (error:String)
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
	catch (error:String)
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

function gc():Int {
	hl.Gc.enable(false);
	hl.Gc.enable(true);
	hl.Gc.major();
	hl.Gc.setMarkThreshold(0.5);
	return hl.Gc.markThreshold() == 0.5 && hl.Gc.heapBytes() == 0.0
		&& hl.Gc.allocatedSinceCollection() == 0.0 ? 0 : 128;
}

function main():Int {
	var result = host() | files() | failures() | moves() | atomic() | numbers() | gc();
	return result == 0 ? 42 : result;
}
