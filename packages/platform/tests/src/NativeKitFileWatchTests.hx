import haxeon.platform.event.EventPump;
import haxeon.platform.system.FileWatch;
import haxeon.platform.system.FileWatchEvent;
import std.fs.Files;
import std.process.Environment;
import std.random.Random;
import std.time.Clock;
import std.time.Instant;

/** FileWatch on the system's watcher: deep changes delivered on the pump, exclusions, a lost registration and removal. */
class NativeKitFileWatchTests {
	public static function run(events:EventPump):Bool {
		var root = temporaryRoot();
		var watch:Null<FileWatch> = null;
		try {
			for (directory in ["a", "a/b", "build", "build/inner", "gone"])
				Files.createDirectory(root + "/" + directory).unwrap();
			var received:Array<FileWatchEvent> = [];
			var opened = switch FileWatch.create(events, event -> received.push(event)) {
				case Ok(created): created;
				case Err(Unsupported):
					deleteTree(root);
					return true;
				case Err(error): throw new Exception("FileWatch.create: " + error.describe());
			};
			watch = opened;
			if (!opened.exclude(root + "/build").isOk())
				throw new Exception("a subtree could not be excluded");
			if (!opened.add(root, true).isOk() || !opened.add(root + "/gone", false).isOk())
				throw new Exception("a directory could not be watched");
			if (!opened.add(root + "/missing", false).match(Err(NotFound)))
				throw new Exception("a missing directory was not NotFound");

			Files.writeText(root + "/build/inner/hidden.txt", "hidden").unwrap();
			Files.writeText(root + "/a/b/deep.txt", "deep").unwrap();
			await(events, () -> changed(received, root + "/a/b/deep.txt"),
				"a change deep in the tree was not reported");
			// The excluded change was written first, so it would have arrived before the deep one.
			if (changed(received, root + "/build/inner/hidden.txt"))
				throw new Exception("a change in an excluded subtree was reported");

			Files.delete(root + "/gone").unwrap();
			await(events, () -> any(received, event -> switch event {
				case Lost(path): FileWatch.pathKey(path) == FileWatch.pathKey(root + "/gone");
				case _: false;
			}), "a deleted registration was not reported lost");
			if (opened.directories().length != 1)
				throw new Exception("a lost registration was kept: " + opened.directories());

			opened.remove(root);
			if (opened.directories().length != 0)
				throw new Exception("removing the root left registrations");
			opened.dispose();
			opened.dispose();
			if (!opened.isDisposed())
				throw new Exception("a disposed watch reports live");
			deleteTree(root);
			return true;
		} catch (error:Exception) {
			println("FAIL: FileWatch: " + error);
			if (watch != null)
				watch.dispose();
			deleteTree(root);
			return false;
		}
	}

	static function any(received:Array<FileWatchEvent>, matches:FileWatchEvent->Bool):Bool {
		for (event in received)
			if (matches(event))
				return true;
		return false;
	}

	static function changed(received:Array<FileWatchEvent>, path:String):Bool {
		var key = FileWatch.pathKey(path);
		return any(received, event -> switch event {
			case Changed(at, _): FileWatch.pathKey(at) == key;
			case _: false;
		});
	}

	static function await(events:EventPump, done:Void->Bool, message:String):Void {
		var deadline = Instant.now().after(5.0);
		while (!done()) {
			if (deadline.isBefore(Instant.now()))
				throw message;
			events.wait(0.05);
			while (events.poll()) {}
		}
	}

	static function temporaryRoot():String {
		var root = Environment.temporaryDirectory()
			.join("haxeon-file-watch-" + (Clock.unixTime() * 1000).toInt() + "-" + Random.fromEntropy().int(100000));
		Files.createDirectory(root).unwrap();
		return Files.canonical(root).unwrap().toString();
	}

	static function deleteTree(path:String):Void
		Files.removeTree(path).unwrap();
}
