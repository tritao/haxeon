package tools;

/**
	Change notifications for directories, used by the watch loop to start compiling right after a save instead of
	waiting for the next poll. A notification names the paths that changed (or says that changes were lost); the caller
	compares its own snapshot for those paths, or for everything, so the watcher never decides what an edit was.
	Unavailable (create returns null) where the platform has no backend or a directory cannot be watched, and the
	caller polls instead. The natives take the path as a String and the watch as an opaque handle, so the CLI binds them
	the same way whether stock Haxe or Haxeon built it.
**/
class DirectoryWatcher {
	#if hl
	// The runtime's std.fs.Watcher natives, which also report each changed path; their watch is an opaque handle the
	// collector closes and their paths Haxe Strings, so they bind the same way whether stock Haxe or Haxeon built the CLI.
	@:hlNative("haxeon_runtime", "__watch_open")
	static function nativeOpen():Null<WatchHandle>
		return null;

	@:hlNative("haxeon_runtime", "__watch_add")
	static function nativeAdd(handle:WatchHandle, path:String, recursive:Bool):Int
		return 1;

	@:hlNative("haxeon_runtime", "__watch_exclude")
	static function nativeExclude(handle:WatchHandle, path:String):Bool
		return false;

	@:hlNative("haxeon_runtime", "__watch_wait")
	static function nativeWait(handle:WatchHandle, milliseconds:Int):Int
		return 2;

	@:hlNative("haxeon_runtime", "__watch_change_count")
	static function nativeChangeCount(handle:WatchHandle):Int
		return 0;

	@:hlNative("haxeon_runtime", "__watch_change_path")
	static function nativeChangePath(handle:WatchHandle, index:Int):Null<String>
		return null;

	@:hlNative("haxeon_runtime", "__watch_close")
	static function nativeClose(handle:WatchHandle):Void {}

	var handle:Null<WatchHandle>;
	#end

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

	/** How many directories are watched: not reported by these natives, so the number of directories added. */
	var added = 0;

	function new() {}

	/** How many directories were added to the watch (a recursive one counts once). */
	public function directories():Int
		return added;

	/**
		Watches each directory (a recursive one with everything under it) but the `excluded` subtrees, or returns null when
		they cannot all be watched.
	**/
	public static function create(directories:Array<{path:String, recursive:Bool}>,
			excluded:Array<String>):Null<DirectoryWatcher> {
		#if hl
		var handle = try nativeOpen() catch (_:Dynamic) null;
		if (handle == null)
			return null;
		for (path in excluded)
			if (!nativeExclude(handle, path)) {
				nativeClose(handle);
				return null;
			}
		for (directory in directories)
			if (nativeAdd(handle, directory.path, directory.recursive) != 0) {
				nativeClose(handle);
				return null;
			}
		var watcher = new DirectoryWatcher();
		watcher.handle = handle;
		watcher.added = directories.length;
		return watcher;
		#else
		return null;
		#end
	}

	/**
		Waits up to `seconds` for a change. True when something changed or changes may have been lost; false on timeout.
		The paths it reports are kept for `takeChanges`.
	**/
	public function wait(seconds:Float):Bool {
		#if hl
		if (handle == null) {
			changed = null;
			return true;
		}
		var result = nativeWait(handle, Std.int(seconds * 1000));
		if (result == 0)
			return false;
		var known = changed;
		if (result != 1 || known == null)
			changed = null;
		else
			for (index in 0...nativeChangeCount(handle)) {
				var path = nativeChangePath(handle, index);
				if (path == null) {
					changed = null;
					break;
				}
				known.push(path);
			}
		// A caller that never takes them (or a tree rewritten wholesale) compares everything instead.
		if (changed != null && changed.length > MAX_CHANGES)
			changed = null;
		return true;
		#else
		changed = null;
		return true;
		#end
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

	public function close():Void {
		#if hl
		if (handle != null)
			nativeClose(handle);
		handle = null;
		#end
	}
}

#if hl
/** The runtime's watch (native/watch/watch.h), opaque here. */
private typedef WatchHandle = hl.Abstract<"realtime_watcher">;
#end
