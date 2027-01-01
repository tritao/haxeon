package build.native;

import compiler.core.InternalError;
import compiler.core.Paths;
import platform.HostFiles;
import std.fs.EntryKind;
import std.fs.Files;
import std.regex.Regex;
import std.thread.Once;

/**
 * In-process native file operations replacing `cmake -P haxeon-replace.cmake` and `cmake -P haxeon-publish.cmake` for
 * shipping libraries and replacing running executables atomically across POSIX and Windows.
 */
class NativeFileOps {
	static final LIBRARY_PATTERN = new Once<Regex>();

	static function libraryPattern():Regex
		return LIBRARY_PATTERN.get(() -> Regex.compile("\\.(dll|hdll|so|so\\..+|dylib)$").unwrap());

	/** Atomically replaces `to` with a copy of `from`, as `HostFiles.replaceFile` does. */
	public static inline function replaceFile(from:String, to:String):Void
		HostFiles.replaceFile(from, to);

	/** Replaces `to` with `from` only when missing or content differs; returns `true` when updated. */
	public static function replaceFileIfChanged(from:String, to:String):Bool {
		if (sameContent(from, to))
			return false;
		replaceFile(from, to);
		return true;
	}

	/**
	 * Publishes runtime libraries from `fromDirs` into `toDir`, skipping unchanged files, moving aside locked Windows
	 * DLLs, recording published names in `.haxeon-published`, and deleting previously published libraries no longer
	 * present. Returns `true` if any file in `toDir` changed.
	 */
	public static function publishLibraries(fromDirs:Array<String>, toDir:String):Bool {
		HostFiles.createDirectory(toDir);
		sweepReplaced(toDir);
		var sources = new Map<String, String>(),
			names:Array<String> = [];
		for (dir in fromDirs) {
			if (!HostFiles.exists(dir) || !HostFiles.isDirectory(dir))
				continue;
			for (entry in HostFiles.readDirectory(dir)) {
				if (!libraryPattern().isMatch(entry))
					continue;
				var full = Paths.join([dir, entry]);
				if (HostFiles.isDirectory(full))
					continue;
				var existing = sources.get(entry);
				if (existing != null)
					throw new InternalError('Both $existing and $dir have $entry; it can be published from only one of them');
				sources.set(entry, dir);
				names.push(entry);
			}
		}
		std.Comparison.sort(names);
		var manifestPath = Paths.join([toDir, ".haxeon-published"]),
			previous = readManifest(manifestPath),
			changed = false;
		// Remove libraries that were previously published here and are no longer produced.
		for (oldName in previous) {
			if (sources.exists(oldName))
				continue;
			var oldPath = Paths.join([toDir, oldName]);
			if (HostFiles.exists(oldPath)) {
				try {
					HostFiles.deleteFile(oldPath);
					changed = true;
				} catch (_:Exception) {}
			}
		}
		for (name in names) {
			var srcDir = sources.get(name);
			if (srcDir == null)
				continue;
			var src = Paths.join([srcDir, name]),
				dest = Paths.join([toDir, name]);
			if (sameContent(src, dest))
				continue;
			HostFiles.replaceFile(src, dest, "replaced");
			changed = true;
		}
		var listing = names.length == 0 ? "" : names.join("\n") + "\n";
		if (!HostFiles.exists(manifestPath) || HostFiles.readText(manifestPath) != listing) {
			HostFiles.writeText(manifestPath, listing);
			changed = true;
		}
		return changed;
	}

	/**
	 * Records `names` in `<dir>/.haxeon-published` and deletes any previously recorded entries that are no longer
	 * present. Keeps `NativeHxonProvider` and `NativeCMakeProvider.pruneAction` aligned on stale library cleanup.
	 */
	public static function recordPublished(dir:String, names:Array<String>):Bool {
		HostFiles.createDirectory(dir);
		var sorted = names.copy();
		std.Comparison.sort(sorted);
		var kept = [for (name in sorted) name => true],
			manifestPath = Paths.join([dir, ".haxeon-published"]),
			previous = readManifest(manifestPath),
			changed = false;
		for (oldName in previous) {
			if (kept.exists(oldName))
				continue;
			var oldPath = Paths.join([dir, oldName]);
			if (HostFiles.exists(oldPath)) {
				try {
					HostFiles.deleteFile(oldPath);
					changed = true;
				} catch (_:Exception) {}
			}
		}
		var listing = sorted.length == 0 ? "" : sorted.join("\n") + "\n";
		if (!HostFiles.exists(manifestPath) || HostFiles.readText(manifestPath) != listing) {
			HostFiles.writeText(manifestPath, listing);
			changed = true;
		}
		return changed;
	}

	/**
	 * Prunes stale native library directories (`stale`, removed whole when containing `.haxeon-published`) and
	 * unpublishes previously recorded libraries from `unpublished` directories in-process, replacing
	 * `cmake -DPRUNE=... -DUNPUBLISH=... -P haxeon-publish.cmake`.
	 */
	public static function prunePublished(stale:Array<String>, unpublished:Array<String>):Bool {
		var changed = false;
		for (directory in stale) {
			var record = Paths.join([directory, ".haxeon-published"]);
			if (!isRealDirectory(directory) || !HostFiles.exists(record))
				continue;
			var listed = readManifest(record);
			_ = Files.removeTree(directory);
			if (HostFiles.exists(directory)) {
				var left = [for (lib in listed) if (entryExists(Paths.join([directory, lib]))) lib];
				HostFiles.writeText(record, left.length == 0 ? "" : left.join("\n") + "\n");
				println('Warning: Cannot remove $directory, the libraries of a package the project no longer builds: a running program probably holds one open. Stop that program and build again.');
			} else {
				println('haxeon: removed $directory, the libraries of a package the project no longer builds');
				changed = true;
			}
		}
		for (directory in unpublished) {
			var record = Paths.join([directory, ".haxeon-published"]);
			if (!HostFiles.exists(record))
				continue;
			var listed = readManifest(record),
				left:Array<String> = [];
			for (lib in listed) {
				var full = Paths.join([directory, lib]);
				if (!entryExists(full))
					continue;
				_ = Files.remove(full);
				if (entryExists(full))
					left.push(lib);
				else
					changed = true;
			}
			sweepReplaced(directory);
			if (left.length > 0) {
				HostFiles.writeText(record, left.join("\n") + "\n");
				println('Warning: Cannot remove ${left.join(", ")} from $directory, libraries no longer published there: a running program probably holds one open. Stop that program and build again.');
			} else {
				_ = Files.remove(record);
				println('haxeon: removed ${listed.join(", ")} from $directory, libraries no longer published there');
				changed = true;
			}
		}
		return changed;
	}

	static function isRealDirectory(path:String):Bool {
		return switch Files.linkMetadata(path) {
			case Ok(meta): meta.kind == EntryKind.Directory;
			case Err(_): false;
		};
	}

	static function entryExists(path:String):Bool
		return Files.linkMetadata(path).match(Ok(_));

	static function sameContent(src:String, dest:String):Bool {
		if (!HostFiles.exists(dest))
			return false;
		var a = HostFiles.status(src),
			b = HostFiles.status(dest);
		if (a.size != b.size)
			return false;
		if (a.modifiedMilliseconds <= b.modifiedMilliseconds)
			return true;
		return HostFiles.readBytes(src).compare(HostFiles.readBytes(dest)) == 0;
	}

	static function readManifest(path:String):Array<String> {
		if (!HostFiles.exists(path))
			return [];
		var result:Array<String> = [];
		for (line in HostFiles.readText(path).split("\n")) {
			var trimmed = line.trim();
			if (trimmed != "" && !trimmed.contains("/") && !trimmed.contains("\\") && trimmed != "."
				&& trimmed != "..")
				result.push(trimmed);
		}
		return result;
	}

	static function sweepReplaced(dir:String):Void {
		if (!HostFiles.exists(dir) || !HostFiles.isDirectory(dir))
			return;
		for (entry in HostFiles.readDirectory(dir))
			if (entry.contains(".replaced-"))
				try HostFiles.deleteFile(Paths.join([dir, entry])) catch (_:Exception) {}
	}
}
