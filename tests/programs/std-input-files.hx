import compiler.core.DynamicJson;
import platform.HostFiles;
import std.build.InputFiles;
import std.bytes.Bytes;
import std.fs.Files;
import std.fs.Path;
import std.process.Command;
import std.process.Environment;

// This build's own directory: the test driver runs a program's builds at once, and on Windows in one directory.
final dir = "out/std-input-files-" + programStem();

// std.build.InputFiles records what a program read when it is started with --record-inputs=FILE: a file's bytes, a path
// that was missing, a directory's listing, and not what the program wrote itself. `unchanged` asks the same questions
// again, so the list says no once a read file changes, a missing one appears or a listing grows. The recording run is this
// program again, started in the mode "record".

/** This program, started again in `mode`. */
function self(mode:String):Command {
	var program = Environment.programPath().toString(), executable = Environment.executablePath().toString();
	var command = program.endsWith(".hl") ? new Command(executable).arg(program) : new Command(program);
	return command.arg(mode);
}

function setCwd(path:String):Bool {
	try {
		Files.setWorkingDirectory(path).unwrap();
		return true;
	} catch (_:Dynamic) {
		return false;
	}
}

/** The recording run: reads, queries and writes through sys and std.fs, then saves the list. */
function record():Int {
	// A query before the program first uses InputFiles: noted all the same, and handed to it once it does.
	// A pending observation is relative to the directory at the read, even if installation happens elsewhere.
	var original = Files.workingDirectory().toString();
	if (!setCwd(dir))
		return 57;
	var exists = HostFiles.exists("./early.txt");
	if (!setCwd(original))
		return 58;
	if (exists)
		return 56;
	if (!InputFiles.isRecording())
		return 50;
	var base:Path = dir;
	if (HostFiles.readText(base.join("read.txt").toString()) != "first")
		return 51;
	if (Files.read(base.join("bytes.bin")).unwrap().length != 3)
		return 52;
	if (HostFiles.exists(base.join("missing.txt").toString()))
		return 53;
	if (HostFiles.readDirectory(base.join("listed").toString()).length != 1)
		return 54;
	HostFiles.writeText(base.join("written.txt").toString(), "output");
	if (HostFiles.readText(base.join("written.txt").toString()) != "output")
		return 55;
	InputFiles.save();
	return 0;
}

/** Whether the list holds `path` (absolute, as the recording run saw it) asked as `kind`. */
function contains(list:Array<Array<String>>, path:Path, kind:String):Bool {
	var full = Files.canonical(path).unwrap().toString();
	for (entry in list)
		if (entry[0] == full && entry[1] == kind)
			return true;
	return false;
}

function check(base:Path):Int {
	if (InputFiles.isRecording())
		return 1;
	Files.write(base.join("read.txt"), Bytes.ofString("first")).unwrap();
	Files.write(base.join("bytes.bin"), Bytes.ofString("abc")).unwrap();
	Files.createDirectory(base.join("listed")).unwrap();
	Files.write(base.join("listed/one"), Bytes.ofString("1")).unwrap();
	var report = base.join("inputs.json");
	switch self("record").arg(InputFiles.FLAG + report.toString()).status() {
		case Ok(Exited(0)):
		case Ok(Exited(code)): return code;
		case _: return 2;
	}
	var text = Files.readText(report).unwrap();
	var list:Array<Array<String>> = DynamicJson.parse(text);
	if (!contains(list, base.join("read.txt"), "text") || !contains(list, base.join("bytes.bin"), "bytes"))
		return 3;
	if (!contains(list, base.join("listed"), "listing"))
		return 4;
	var missing = Files.canonical(base).unwrap().join("missing.txt").toString();
	if (!list.any(entry -> entry[0] == missing && entry[1] == "exists" && entry[2] == "0"))
		return 12;
	var early = Files.canonical(base).unwrap().join("early.txt").toString();
	if (!list.any(entry -> entry[0] == early && entry[1] == "exists" && entry[2] == "0"))
		return 13;
	for (entry in list)
		if (entry[0].utf8Bytes().indexOf("written.txt") >= 0)
			return 5;
	if (!InputFiles.unchanged(text))
		return 6;
	Files.write(base.join("read.txt"), Bytes.ofString("second")).unwrap();
	if (InputFiles.unchanged(text))
		return 7;
	Files.write(base.join("read.txt"), Bytes.ofString("first")).unwrap();
	if (!InputFiles.unchanged(text))
		return 8;
	Files.write(base.join("missing.txt"), Bytes.ofString("now here")).unwrap();
	if (InputFiles.unchanged(text))
		return 9;
	Files.delete(base.join("missing.txt")).unwrap();
	Files.write(base.join("listed/two"), Bytes.ofString("2")).unwrap();
	if (InputFiles.unchanged(text))
		return 10;
	if (InputFiles.unchanged("not json"))
		return 11;
	return 0;
}

function programStem():String {
	#if wasm
	return "";
	#else
	return Environment.programPath().name().split(".")[0];
	#end
}

function main():Int {
	var arguments = InputFiles.arguments();
	if (arguments.length > 0 && arguments[0] == "record")
		return record();
	var base:Path = dir;
	Files.removeTree(base).unwrap();
	Files.createDirectory(base).unwrap();
	var failed = check(base);
	Files.removeTree(base).unwrap();
	return failed == 0 ? 42 : failed;
}
