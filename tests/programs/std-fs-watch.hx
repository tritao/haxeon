import std.fs.ChangeKind;
import std.fs.FileError;
import std.fs.Files;
import std.fs.Path;
import std.fs.WatchEvent;
import std.fs.Watcher;
import std.time.Clock;
#if !wasm
import std.process.Environment;
#end

// This build's own directory: the test driver runs a program's builds at once, and on Windows in one directory.
final dir = "out/std-fs-watch-" + programStem();

// std.fs.Watcher reports each path added, removed or modified under a watched directory, leaves an excluded subtree
// out, watches a directory created under a recursive one, reports a save by rename at once, says why a directory
// cannot be watched, and wakes from another thread. Where the system offers no watching (Wasm), open is Unsupported.

function failure<T>(result:Result<T, FileError>):String
	return switch result {
		case Ok(_): "ok";
		case Err(error): error.describe();
	}

#if !wasm
/** Waits until `seen` holds an event matching `wanted`, for up to five seconds. */
function await(watcher:Watcher, seen:Array<WatchEvent>, wanted:WatchEvent->Bool):Bool {
	var deadline = Clock.unixTime() + 5;
	while (Clock.unixTime() < deadline) {
		for (event in seen)
			if (wanted(event))
				return true;
		for (event in watcher.wait(0.25))
			seen.push(event);
	}
	return false;
}

function changed(path:String, kind:ChangeKind):WatchEvent->Bool
	return event -> switch event {
		case Changed(at, happened): at.toString() == path && happened == kind;
		case Rescan: false;
	};

#end

function programStem():String {
	#if wasm
	return "";
	#else
	return Environment.programPath().name().split(".")[0];
	#end
}

function main():Int {
	#if wasm
	return Watcher.open().match(Err(Unsupported)) ? 42 : 1;
	#else
	var watcher = switch Watcher.open() {
		case Ok(opened): opened;
		case Err(Unsupported): return 42;
		case Err(error): return 1;
	};
	var base = dir;
	Files.removeTree(base).unwrap();
	Files.createDirectory('$base/sub').unwrap();
	Files.createDirectory('$base/skip').unwrap();
	Files.writeText('$base/file.txt', "file").unwrap();
	if (failure(watcher.add('$base/missing', true)) != "not found"
		|| failure(watcher.add('$base/file.txt')) != "not a directory")
		return 2;
	if (failure(watcher.exclude('$base/skip')) != "ok")
		return 11;
	if (failure(watcher.add(base, true)) != "ok" || failure(watcher.add(base, true)) != "ok")
		return 3;
	var seen:Array<WatchEvent> = [];
	Files.writeText('$base/sub/deep.txt', "deep").unwrap();
	Files.writeText('$base/skip/hidden.txt', "hidden").unwrap();
	Files.delete('$base/file.txt').unwrap();
	if (!await(watcher, seen, changed('$base/sub/deep.txt', Added))
		|| !await(watcher, seen, changed('$base/file.txt', Removed)))
		return 4;
	Files.createDirectory('$base/new').unwrap();
	if (!await(watcher, seen, changed('$base/new', Added)))
		return 5;
	Files.writeText('$base/new/later.txt', "later").unwrap();
	if (!await(watcher, seen, changed('$base/new/later.txt', Added)))
		return 6;
	if (seen.filter(changed('$base/skip/hidden.txt', Added)).length != 0)
		return 7;

	// An editor saving by rename: the saved path is reported within tens of milliseconds, not a polling interval.
	while (watcher.wait(0.05).length > 0) {}
	var saved:Array<WatchEvent> = [], saving = Clock.unixTime();
	Files.writeText('$base/sub/deep.txt.tmp', "saved").unwrap();
	Files.rename('$base/sub/deep.txt.tmp', '$base/sub/deep.txt').unwrap();
	if (!await(watcher, saved, event -> switch event {
		case Changed(at, _): at.toString() == '$base/sub/deep.txt';
		case Rescan: false;
	}))
		return 12;
	if (Clock.unixTime() - saving > 0.25)
		return 13;

	// A wake from another thread ends a wait that would last a minute.
	var started = Clock.unixTime();
	std.thread.Thread.spawn("worker", () -> {
		Clock.sleep(0.1);
		watcher.wake();
	});
	_ = watcher.wait(60);
	if (Clock.unixTime() - started > 30)
		return 8;

	if (failure(watcher.remove(base)) != "ok" || failure(watcher.remove(base)) != "not found")
		return 9;
	watcher.close();
	var threw = false;
	try
		_ = watcher.wait(0)
	catch (error:Exception)
		threw = true;
	Files.removeTree(base).unwrap();
	return threw && watcher.isClosed() ? 42 : 10;
	#end
}
