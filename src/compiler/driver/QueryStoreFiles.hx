package compiler.driver;

import compiler.query.QueryStore.StoreUnreadable;
import haxe.io.Bytes;
import sys.FileSystem;
import sys.io.File;

/**
 * A query store on disk (ADR 0025 decision 6): a directory of numbered segments (`QueryDatabase.save`), loaded oldest first from
 * the newest whole one, which a compaction writes and whose name says so. A segment is never written in place: it is written to a
 * temporary file and renamed to the next number, with a name no other segment has (`SegmentFile.id`): numbers start again when a
 * store is discarded or evicted, so a segment of what changed names the one it was made from, and is read only after it. The
 * segments before the newest whole one are no longer the store's, and go when
 * a process holding the lock can remove them: a process that maps one (Windows) keeps it until it exits. Processes that share a
 * store take its lock to read or write it, and a segment of what changed goes only after the segment it was made from: when
 * another process wrote since, or started the store again, the store is written whole (`save`).
 */
class QueryStoreFiles {
	static inline final SUFFIX = ".segment";

	/** What a whole segment's name ends with, before `SUFFIX`. */
	static inline final WHOLE = ".whole";
	static inline final LOCK = "store.lock";

	/** A file whose time is when a process last read or wrote the store, which eviction goes by (`evict`). */
	static inline final USED = "used";

	/** How long a store nobody reads or writes is kept, and how large the stores of one directory grow (`evict`). */
	static inline final KEPT_SECONDS = 14.0 * 24 * 3600;

	static inline final KEPT_BYTES = 2.0 * 1024 * 1024 * 1024;

	/** How long a process waits for another to finish reading or writing the store before it goes on without it. */
	static inline final LOCK_WAIT_SECONDS = 60.0;

	/** The tip of no store: what `save` is given to write the store whole. */
	public static inline final NO_TIP = "";

	/**
	 * The segments of the store in `directory`, oldest first, and the id of the last (its tip, which `save` is given); none,
	 * at `NO_TIP`, when there is no store or another process holds it too long. Throws `StoreUnreadable` when a segment cannot be
	 * read.
	 */
	public static function read(directory:String):StoreSegments {
		var empty:StoreSegments = {segments: [], tip: NO_TIP};
		// When a writer is writing the store's first segment, `LOCK` exists before any `.segment` file is renamed into place.
		if (files(directory).length == 0 && !FileSystem.exists(haxe.io.Path.join([directory, LOCK])))
			return empty;
		var release = lock(directory);
		if (release == null)
			return empty;
		try {
			removeReplaced(directory);
			var live = live(directory);
			var result:StoreSegments = {
				segments: [for (file in live) segment(file.path)],
				tip: live.length == 0 ? NO_TIP : live[live.length - 1].id
			};
			if (live.length > 0)
				File.saveContent(haxe.io.Path.join([directory, USED]), "");
			release();
			return result;
		} catch (error:haxe.Exception) {
			release();
			throw new StoreUnreadable("a query store segment could not be read: " + error.message);
		}
	}

	/**
	 * Read-only, lock-free snapshot of the completed segments in `directory`, oldest first: never acquires `store.lock`, never
	 * deletes replaced segments, and never writes `used`, so a language server warm-booting from a project build cache never
	 * blocks or contends with concurrent `haxeon build` writes. Because segments are written to `.tmp.*` files and atomically
	 * renamed into place, every live `.segment` file is complete and immutable; if a segment disappears concurrently or cannot
	 * be read, returns an empty result instead of modifying the directory.
	 */
	public static function readOnly(directory:String):StoreSegments {
		var empty:StoreSegments = {segments: [], tip: NO_TIP};
		try {
			var liveSegments = live(directory);
			if (liveSegments.length == 0)
				return empty;
			return {
				segments: [for (file in liveSegments) segment(file.path)],
				tip: liveSegments[liveSegments.length - 1].id
			};
		} catch (_:haxe.Exception) {
			return empty;
		}
	}

	/** Approximate last-used timestamp (seconds since epoch) of the store in `directory`, or 0.0 when unavailable. */
	public static function lastUsedTime(directory:String):Float {
		try {
			var used = haxe.io.Path.join([directory, USED]);
			if (FileSystem.exists(used))
				return FileSystem.stat(used).mtime.getTime() / 1000.0;
			var newest = 0.0;
			for (file in live(directory)) {
				var mtime = FileSystem.stat(file.path).mtime.getTime() / 1000.0;
				if (mtime > newest)
					newest = mtime;
			}
			return newest;
		} catch (_:haxe.Exception) {
			return 0.0;
		}
	}

	/**
	 * The paths of the store's segments in `directory`, newest first. When the store has a lock file, takes the lock so a
	 * reader started right after a writer that returned early observes the segment it was writing.
	 */
	public static function newestFirst(directory:String):Array<String> {
		if (FileSystem.exists(haxe.io.Path.join([directory, LOCK]))) {
			var release = lock(directory);
			if (release == null)
				return [];
			try {
				var paths = [for (file in live(directory)) file.path];
				paths.reverse();
				release();
				return paths;
			} catch (error:haxe.Exception) {
				release();
				throw error;
			}
		}
		var paths = [for (file in live(directory)) file.path];
		paths.reverse();
		return paths;
	}

	/**
	 * The bytes of the segment at `path`. On HashLink they are mapped read-only, read where they lie and unmapped once nothing
	 * holds them (a segment is never written in place), falling back to reading the file whole when mapping fails or on targets
	 * without native mapping. Throws when the file cannot be read.
	 */
	public static function segment(path:String):Bytes {
		#if hl
		var mapped = runtime.StoreNatives.map(path);
		if (mapped != null)
			return mapped;
		#end
		return File.getBytes(path);
	}

	/**
	 * The mapped bytes of the segment of `directory` called `id` (a tip `save` gave), or null when it is gone or cannot be mapped: for a
	 * process that reads again what it wrote, in place of holding it. The file is never written again, and its mapping outlives its
	 * name, so a store another process replaces or evicts leaves the bytes readable.
	 */
	public static function mappedSegment(directory:String, id:String):Null<Bytes> {
		#if hl
		for (file in files(directory))
			if (file.id == id)
				return runtime.StoreNatives.map(file.path);
		#end
		return null;
	}

	/**
	 * Opens the segment at `path`, passes its bytes to `use`, and deterministically releases any OS memory mapping before
	 * returning or rethrowing. Returns `null` when the segment cannot be opened.
	 */
	public static function withSegment<T>(path:String, use:(Bytes) -> T):Null<T> {
		var bytes:Null<Bytes> = try segment(path) catch (_:haxe.Exception) null;
		if (bytes == null)
			return null;
		try {
			var result = use(bytes);
			runtime.StoreNatives.unmap(bytes);
			return result;
		} catch (error:haxe.Exception) {
			runtime.StoreNatives.unmap(bytes);
			throw error;
		}
	}

	/** Deterministically releases any OS memory mappings backing `segments`. */
	public static function unmapAll(segments:Null<Array<Bytes>>):Void {
		if (segments == null)
			return;
		for (bytes in segments)
			runtime.StoreNatives.unmap(bytes);
	}

	/**
	 * How many bytes of segments the process maps now: a segment is unmapped once nothing read from it in place is left, which the
	 * collector finds. 0 where segments are read into memory instead.
	 */
	public static function mappedBytes():Float {
		#if hl
		return runtime.StoreNatives.mappedBytes();
		#else
		return 0;
		#end
	}

	/**
	 * Takes the pages of the mapped segments out of the process's resident memory, for a server that waits: a session that started
	 * from a store read most of it, and reads little of it again. What it does read comes back from the system's page cache.
	 */
	public static function evictMapped():Void {
		#if hl
		runtime.StoreNatives.evictMapped();
		#end
	}

	/**
	 * Writes the segment `write` streams to the output it is given (`QueryDatabase.stream`) after segment `tip`, the last this
	 * process loaded or wrote: one of what changed since (`write(false, _)`), or a whole one that replaces the store
	 * (`write(true, _)`) when the store's last segment is another, or the store has `compactAt` segments. The segment is written
	 * to a file of its own as it is made, its checksum then taken over the file and put in its prologue, and the file is named
	 * only then. Returns the new tip, or null, writing nothing, when another process held the store too long.
	 */
	public static function save(directory:String, tip:String, compactAt:Int,
			write:(Bool, compiler.query.QueryStore.QueryStoreOutput) -> Void):Null<String> {
		if (!FileSystem.exists(directory))
			FileSystem.createDirectory(directory);
		var release = lock(directory);
		if (release == null)
			return null;
		try {
			var older = files(directory),
				last = older.length == 0 ? 0 : older[older.length - 1].number,
				segments = live(directory);
			var whole = tip == NO_TIP || segments.length == 0 || segments.length >= compactAt
				|| segments[segments.length - 1].id != tip || older[older.length - 1].id != tip;
			var id = newId(),
				target = path(directory, last + 1, id, whole ? null : tip),
				temporary = target + ".tmp." + Std.string(Std.random(0x3fffffff));
			var output = new StreamedSegment(temporary);
			try {
				write(whole, output);
				output.finish();
			} catch (error:haxe.Exception) {
				output.close();
				FileSystem.deleteFile(temporary);
				throw error;
			}
			CompilerDriver.replaceFile(temporary, target);
			if (whole)
				removeReplaced(directory);
			File.saveContent(haxe.io.Path.join([directory, USED]), "");
			release();
			return id;
		} catch (error:haxe.Exception) {
			release();
			throw error;
		}
	}

	/** Removes the store in `directory`, which could not be read: its segments, and what a writer that stopped left. */
	public static function discard(directory:String):Void {
		var release = lock(directory);
		if (release == null)
			return;
		remove(directory, files(directory));
		release();
	}

	/**
	 * Removes the stores in `root` other than `current` that nobody read or wrote for `keptSeconds`, then the least recently used
	 * of them while the stores there hold more than `keptBytes`. A store another process holds is left.
	 */
	public static function evict(root:String, current:String, keptSeconds:Float = KEPT_SECONDS,
			keptBytes:Float = KEPT_BYTES):Void {
		var entries:Null<Array<String>> = try FileSystem.readDirectory(root) catch (_:haxe.Exception) null;
		if (entries == null)
			return;
		var now = Sys.time(),
			normalizedCurrent = haxe.io.Path.normalize(current),
			stores:Array<{directory:String, used:Float, bytes:Float}> = [],
			total = 0.0;
		for (name in entries) {
			var directory = haxe.io.Path.join([root, name]);
			var isDir = try FileSystem.exists(directory)
				&& FileSystem.isDirectory(directory) catch (_:haxe.Exception) false;
			if (!isDir)
				continue;
			var used = haxe.io.Path.join([directory, USED]),
				bytes = 0.0;
			for (file in files(directory))
				try
					bytes += FileSystem.stat(file.path).size
				catch (_:haxe.Exception) {}
			total += bytes;
			if (haxe.io.Path.normalize(directory) != normalizedCurrent) {
				var usedTime = 0.0;
				try
					if (FileSystem.exists(used))
						usedTime = FileSystem.stat(used).mtime.getTime() / 1000
				catch (_:haxe.Exception) {}
				stores.push({
					directory: directory,
					used: usedTime,
					bytes: bytes
				});
			}
		}
		stores.sort((left, right) -> left.used < right.used ? -1 : left.used > right.used ? 1 : 0);
		for (store in stores)
			if (now - store.used > keptSeconds || total > keptBytes) {
				var releaseLock = tryLock(haxe.io.Path.join([store.directory, LOCK]));
				if (releaseLock == null)
					continue;
				remove(store.directory, files(store.directory));
				try
					FileSystem.deleteFile(haxe.io.Path.join([store.directory, USED]))
				catch (_:haxe.Exception) {}
				total -= store.bytes;
				releaseLock();
				// The lock's file and the directory go once the lock is released, which Windows requires: a process that took
				// the lock meanwhile finds an empty store, and deleting only the lock file leaves any new segment it wrote.
				try {
					FileSystem.deleteFile(haxe.io.Path.join([store.directory, LOCK]));
					FileSystem.deleteDirectory(store.directory);
				} catch (_:haxe.Exception) {}
			}
	}

	/** The stores under `root`, one directory per store identity (`CompilerSession.storeDirectory`), by name. */
	public static function stores(root:String):Array<String> {
		if (!FileSystem.exists(root))
			return [];
		var names = [for (name in FileSystem.readDirectory(root)) if (FileSystem.isDirectory(haxe.io.Path.join([
			root,
			name
		]))) name];
		names.sort(Reflect.compare);
		return [for (name in names) haxe.io.Path.join([root, name])];
	}

	/** How many segments the store has: from its newest whole one. */
	public static function count(directory:String):Int
		return live(directory).length;

	/** Removes `files` and what a writer that stopped left, leaving what cannot be removed yet for a later process. */
	static function remove(directory:String, files:Array<SegmentFile>):Void {
		for (file in files)
			try
				FileSystem.deleteFile(file.path)
			catch (_:haxe.Exception) {}
		var entries:Null<Array<String>> = try FileSystem.readDirectory(directory) catch (_:haxe.Exception) null;
		if (entries != null)
			for (name in entries)
				if (name.indexOf(SUFFIX + ".tmp.") >= 0)
					try
						FileSystem.deleteFile(haxe.io.Path.join([directory, name]))
					catch (_:haxe.Exception) {}
	}

	/** Removes the segments before the newest whole one, which it replaced. */
	static function removeReplaced(directory:String):Void {
		var all = files(directory), start = all.length;
		while (start > 0 && !all[start - 1].whole)
			start--;
		if (start > 1)
			remove(directory, all.slice(0, start - 1));
	}

	/**
	 * The store's segments: its newest whole one and those after it, oldest first, up to the first that does not follow the one
	 * before it, as when one between them is gone; none when it has no whole one.
	 */
	static function live(directory:String):Array<SegmentFile> {
		var all = files(directory), start = all.length;
		while (start > 0 && !all[start - 1].whole)
			start--;
		if (start == 0)
			return [];
		var end = start;
		while (end < all.length && all[end].after == all[end - 1].id)
			end++;
		return all.slice(start - 1, end);
	}

	/** Takes the lock of `file` without waiting; returns its release, or null when another process holds it. */
	static function tryLock(file:String):Null<() -> Void>
		return switch std.fs.FileLock.tryAcquire(file) {
			case Ok(held) if (held != null): () -> held.release();
			case _: null;
		}

	/** Takes the store's lock, waiting while another process holds it; returns its release, or null after the wait. */
	static function lock(directory:String):Null<() -> Void> {
		var file = haxe.io.Path.join([directory, LOCK]), deadline = Sys.time() + LOCK_WAIT_SECONDS;
		while (true) {
			var releaseLock = tryLock(file);
			if (releaseLock != null)
				return releaseLock;
			if (Sys.time() >= deadline)
				return null;
			Sys.sleep(0.01);
		}
	}

	/** Every segment file in `directory`, the store's and those it replaced, by number. */
	static function files(directory:String):Array<SegmentFile> {
		var entries:Null<Array<String>> = try {
			if (!FileSystem.exists(directory) || !FileSystem.isDirectory(directory))
				null;
			else
				FileSystem.readDirectory(directory);
		} catch (_:haxe.Exception) null;
		if (entries == null)
			return [];
		var result:Array<SegmentFile> = [];
		for (name in entries)
			if (StringTools.endsWith(name, SUFFIX)) {
				var stem = name.substr(0, name.length - SUFFIX.length), whole = StringTools.endsWith(stem, WHOLE);
				// `<number>-<id>` for a whole segment, `<number>-<id>-<the id it follows>` for another (`path`).
				var parts = (whole ? stem.substr(0, stem.length - WHOLE.length) : stem).split("-");
				var number = Std.parseInt(parts[0]) ?? 0;
				if (number > 0)
					result.push({
						number: number,
						id: parts.length > 1 ? parts[1] : "",
						after: parts.length > 2 ? parts[2] : null,
						whole: whole,
						path: haxe.io.Path.join([directory, name])
					});
			}
		// Two of one number, which only a lock that did not hold gives, are in the same order for every process.
		result.sort((left, right) -> left.number != right.number ? left.number - right.number
			: Reflect.compare(left.path, right.path));
		return result;
	}

	/** The path of segment `number`, called `id`: one of what changed since the segment `after`, or a whole one when that is null. */
	static function path(directory:String, number:Int, id:String, after:Null<String>):String
		return haxe.io.Path.join([
			directory,
			StringTools.lpad(Std.string(number), "0", 8) + "-" + id + (after == null ? WHOLE : "-" + after) + SUFFIX
		]);

	/** An id no other segment has: the time to the microsecond, which orders nothing, and a random number. */
	static function newId():String {
		var now = Sys.time(), seconds = Math.ffloor(now);
		return (StringTools.hex(Std.int(seconds % 0x40000000), 8) + StringTools.hex(Std.int((now - seconds) * 1e6), 5)
			+ StringTools.hex(Std.random(0x3fffffff), 8)).toLowerCase();
	}
}

/**
 * A segment file: its number, the id only it has, the id of the segment it was made from (null for a whole one), whether it is
 * whole (a compaction's, which the store starts from), and its path.
 */
typedef SegmentFile = {
	final number:Int;
	final id:String;
	final after:Null<String>;
	final whole:Bool;
	final path:String;
}

/** A store's segments as one read gives them, oldest first, and the id of the last (`QueryStoreFiles.save`). */
typedef StoreSegments = {
	final segments:Array<Bytes>;
	final tip:String;
}

/**
 * A segment streamed to a file (`QueryStoreFiles.save`): appended as it is written, with its trailer checksum written to the
 * prologue at `finish` when provided by `QueryStoreWriter.finishStream`.
 */
private class StreamedSegment implements compiler.query.QueryStore.QueryStoreOutput {
	final output:sys.io.FileOutput;
	var checksumFirst = 0;
	var checksumSecond = 0;
	var hasChecksum = false;
	var open = true;

	public function new(path:String)
		output = File.write(path, true);

	public function append(bytes:Bytes, from:Int, length:Int):Void
		output.writeFullBytes(bytes, from, length);

	public function setChecksum(first:Int, second:Int):Void {
		checksumFirst = first;
		checksumSecond = second;
		hasChecksum = true;
	}

	/** Writes the trailer checksum into the prologue (when streamed) and closes the file. */
	public function finish():Void
		if (open) {
			open = false;
			if (hasChecksum) {
				output.seek(8, sys.io.FileSeek.SeekBegin);
				output.writeInt32(checksumFirst);
				output.writeInt32(checksumSecond);
			}
			output.close();
		}

	public function close():Void
		if (open) {
			open = false;
			output.close();
		}
}
