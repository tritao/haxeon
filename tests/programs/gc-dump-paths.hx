// Collector.writeCensus and Collector.writeHeapDump write the file their String argument names, exactly. A path handed to a native as a C string
// needs a NUL terminator; without one the file was written as "census.json!".
import platform.HostFiles;
import std.memory.Collector;
#if !wasm
import std.process.Environment;
#end

class Box {
	public final value:Int;

	public function new(value:Int)
		this.value = value;
}

function clear(directory:String):Void {
	if (!HostFiles.exists(directory)) {
		HostFiles.createDirectory(directory);
		return;
	}
	for (name in HostFiles.readDirectory(directory))
		HostFiles.deleteFile(directory + "/" + name);
}

function sizeOf(path:String):Int
	return HostFiles.exists(path) ? HostFiles.status(path).size : -1;

function programStem():String {
	#if wasm
	return "";
	#else
	return Environment.programPath().name().split(".")[0];
	#end
}

function main():Int {
	// A directory of this build's own: the test driver runs a program's builds at once, and on Windows in one directory.
	var directory = "out/" + programStem()
		+ "-dumps-é";
	clear(directory);
	Collector.startCensus(0);
	var kept = [for (i in 0...100) new Box(i)];
	Collector.stopCensus();
	Collector.writeCensus(directory + "/census.json");
	Collector.writeHeapDump(directory + "/heap-é.dump");
	var names = HostFiles.readDirectory(directory);
	names.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
	var exact = names.length == 2 && names[0] == "census.json" && names[1] == "heap-é.dump";
	var written = exact && sizeOf(directory + "/census.json") > 0 && sizeOf(directory + "/heap-é.dump") > 0;
	clear(directory);
	HostFiles.deleteDirectory(directory);
	return written && kept.length == 100 ? 42 : exact ? 2 : 1;
}
