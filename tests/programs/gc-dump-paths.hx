// Collector.writeCensus and Collector.writeHeapDump write the file their String argument names, exactly. A path handed to a native as a C string
// needs a NUL terminator; without one the file was written as "census.json!".
import std.memory.Collector;
import sys.FileSystem;

class Box {
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

function clear(directory:String):Void {
	if (!FileSystem.exists(directory)) {
		FileSystem.createDirectory(directory);
		return;
	}
	for (name in FileSystem.readDirectory(directory))
		FileSystem.deleteFile(directory + "/" + name);
}

function sizeOf(path:String):Int
	return FileSystem.exists(path) ? FileSystem.stat(path).size : -1;

function main():Int {
	// A directory of this build's own: the test driver runs a program's builds at once, and on Windows in one directory.
	var directory = "out/" + haxe.io.Path.withoutExtension(haxe.io.Path.withoutDirectory(Sys.programPath()))
		+ "-dumps-é";
	clear(directory);
	Collector.startCensus(0);
	var kept = [for (i in 0...100) new Box(i)];
	Collector.stopCensus();
	Collector.writeCensus(directory + "/census.json");
	Collector.writeHeapDump(directory + "/heap-é.dump");
	var names = FileSystem.readDirectory(directory);
	names.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
	var exact = names.length == 2 && names[0] == "census.json" && names[1] == "heap-é.dump";
	var written = exact && sizeOf(directory + "/census.json") > 0 && sizeOf(directory + "/heap-é.dump") > 0;
	clear(directory);
	FileSystem.deleteDirectory(directory);
	return written && kept.length == 100 ? 42 : exact ? 2 : 1;
}
