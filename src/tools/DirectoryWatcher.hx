package tools;

import std.fs.Path;
import std.fs.Watcher;

/**
	Change notifications for directories, used by the watch loop to start compiling right after a save instead of
	waiting for the next poll. A notification names the paths that changed (or says that changes were lost); the caller
	compares its own snapshot for those paths, or for everything, so the watcher never decides what an edit was.
	Unavailable (create returns null) where the platform has no backend or a directory cannot be watched, and the
	caller polls instead. It keeps the paths `std.fs.Watcher` reports until the loop takes them.
**/
class DirectoryWatcher {
	final watcher:Watcher;

	/** The paths changed since `takeChanges` was last called, or null when changes may have been lost. */
	var changed:Null<Array<String>> = [];

	/** The watcher's backend on this platform (native/watch/watch.c), which the watch loop names. */
	public static final BACKEND = switch Sys.systemName() {
		case "Windows": "ReadDirectoryChangesW";
		case "Linux": "inotify";
		case "Mac": "FSEvents";
		case _: "none";
	};

	static inline final MAX_CHANGES = 4096;

	final added:Int;

	function new(watcher:Watcher, added:Int) {
		this.watcher = watcher;
		this.added = added;
	}

	/** How many directories were added to the watch (a recursive one counts once). */
	public function directories():Int
		return added;

	/**
		Watches each directory (a recursive one with everything under it) but the `excluded` subtrees, or returns null when
		they cannot all be watched.
	**/
	public static function create(directories:Array<{path:String, recursive:Bool}>,
			excluded:Array<String>):Null<DirectoryWatcher> {
		var watcher = switch Watcher.open() {
			case Ok(opened): opened;
			case Err(_): return null;
		};
		for (path in excluded)
			if (watcher.exclude(Path.of(path)).isErr()) {
				watcher.close();
				return null;
			}
		for (directory in directories)
			if (watcher.add(Path.of(directory.path), directory.recursive).isErr()) {
				watcher.close();
				return null;
			}
		return new DirectoryWatcher(watcher, directories.length);
	}

	/**
		Waits up to `seconds` for a change. True when something changed or changes may have been lost; false on timeout.
		The paths it reports are kept for `takeChanges`.
	**/
	public function wait(seconds:Float):Bool {
		var events = watcher.wait(seconds);
		if (events.length == 0)
			return false;
		for (event in events)
			switch event {
				case Changed(path, _):
					var known = changed;
					if (known != null)
						known.push(path.toString());
				case Rescan:
					changed = null;
			}
		// A caller that never takes them (or a tree rewritten wholesale) compares everything instead.
		var known = changed;
		if (known != null && known.length > MAX_CHANGES)
			changed = null;
		return true;
	}

	/**
		The paths (with '/' separators, under the directory they were watched by) that changed since the last call, or null
		when changes may have been lost and the caller must compare everything. Starts the next set.
	**/
	public function takeChanges():Null<Array<String>> {
		var result = changed;
		changed = [];
		return result;
	}

	/** Forgets the changes reported so far: the caller compared everything. */
	public function clearChanges():Void
		changed = [];

	public function close():Void
		watcher.close();
}
