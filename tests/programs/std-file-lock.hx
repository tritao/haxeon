import std.fs.FileLock;
import std.fs.Files;
import std.fs.Path;
#if !wasm
import std.process.Command;
import std.process.Environment;
import std.process.OperatingSystem;
#end

// This build's own directory: the test driver runs a program's builds at once, and on Windows in one directory.
final dir = "out/std-file-lock-" + programStem();

// std.fs.FileLock: one holder at a time, taken without waiting, given up by `release`; a lock file another user could
// reach is refused. Files.createPrivateDirectory: a directory only this user reaches, made so again when it was not.

function failure<T>(result:Result<T, std.fs.FileError>):String
	return switch result {
		case Ok(_): "ok";
		case Err(error): error.describe();
	}

function locks(base:Path):Int {
	var path = base.join("session.lock");
	var first = FileLock.tryAcquire(path).unwrap();
	if (first == null)
		return 1;
	// A second open of the file is a second holder, in this process as in another.
	if (FileLock.tryAcquire(path).unwrap() != null)
		return 2;
	first.release();
	first.release();
	var second = FileLock.tryAcquire(path).unwrap();
	if (second == null)
		return 3;
	second.release();
	if (Environment.operatingSystem() != OperatingSystem.Windows) {
		// Readable by others: not a lock file this user alone controls.
		var shared = base.join("shared.lock");
		Files.writeText(shared, "").unwrap();
		run("chmod", ["644", shared.toString()]);
		if (failure(FileLock.tryAcquire(shared)) != "permission denied")
			return 4;
	}
	if (failure(FileLock.tryAcquire(base.join("missing/session.lock"))) != "not found")
		return 5;
	return 0;
}

function privateDirectories(base:Path):Int {
	var path = base.join("state");
	if (failure(Files.createPrivateDirectory(path)) != "ok" || failure(Files.createPrivateDirectory(path)) != "ok")
		return 10;
	if (!Files.metadata(path).unwrap().isDirectory())
		return 11;
	if (Environment.operatingSystem() != OperatingSystem.Windows) {
		// Answered only once the directory checks private again.
		run("chmod", ["755", path.toString()]);
		if (failure(Files.createPrivateDirectory(path)) != "ok")
			return 12;
	}
	if (failure(Files.createPrivateDirectory(base.join("missing/state"))) != "not found")
		return 14;
	return 0;
}

function programStem():String {
	#if wasm
	return "";
	#else
	return Environment.programPath().name().split(".")[0];
	#end
}

#if !wasm
function run(program:String, arguments:Array<String>):Int
	return switch new Command(program).args(arguments).status().unwrap() {
		case Exited(code): code;
		case Signaled(_): -1;
	};
#end

function main():Int {
	var base:Path = dir;
	Files.removeTree(base).unwrap();
	Files.createDirectory(base).unwrap();
	var failed = locks(base);
	if (failed == 0)
		failed = privateDirectories(base);
	Files.removeTree(base).unwrap();
	return failed == 0 ? 42 : failed;
}
