package compiler.tools;

import compiler.query.QueryStore.StoreUnreadable;
import haxe.io.Bytes;
import sys.FileSystem;
import sys.io.File;

/**
 * A query store on disk (ADR 0025 decision 6): a directory of numbered segments (`QueryDatabase.save`), loaded oldest first. A
 * segment is never written in place: it is written to a temporary file and renamed to the next number, and a compaction writes
 * a whole segment under the next number before it removes the older ones. Processes that share a store take its lock to read
 * or write it, so none reads segments another is removing, and a segment of what changed goes only after the segment it was
 * made from: when another process wrote since, the store is written whole (`save`).
 */
class QueryStoreFiles {
	static inline final SUFFIX = ".segment";
	static inline final LOCK = "store.lock";

	/** A file whose time is when a process last read or wrote the store, which eviction goes by (`evict`). */
	static inline final USED = "used";

	/** How long a store nobody reads or writes is kept, and how large the stores of one directory grow (`evict`). */
	static inline final KEPT_SECONDS = 14.0 * 24 * 3600;

	static inline final KEPT_BYTES = 2.0 * 1024 * 1024 * 1024;

	/** How long a process waits for another to finish reading or writing the store before it goes on without it. */
	static inline final LOCK_WAIT_SECONDS = 60.0;

	/**
	 * The segments of the store in `directory`, oldest first, and the number of the last (its tip, which `save` is given); none,
	 * at tip 0, when there is no store or another process holds it too long. Throws `StoreUnreadable` when a segment cannot be
	 * read.
	 */
	public static function read(directory:String):StoreSegments {
		var empty:StoreSegments = {segments: [], tip: 0};
		if (numbers(directory).length == 0)
			return empty;
		var release = lock(directory);
		if (release == null)
			return empty;
		try {
			var numbers = numbers(directory);
			var result:StoreSegments = {
				segments: [for (number in numbers) File.getBytes(path(directory, number))],
				tip: numbers.length == 0 ? 0 : numbers[numbers.length - 1]
			};
			File.saveContent(haxe.io.Path.join([directory, USED]), "");
			release();
			return result;
		} catch (error:haxe.Exception) {
			release();
			throw new StoreUnreadable("a query store segment could not be read: " + error.message);
		}
	}

	/** The paths of the store's segments in `directory`, newest first, read without the lock: a reader checks each. */
	public static function newestFirst(directory:String):Array<String> {
		var paths = [for (number in numbers(directory)) path(directory, number)];
		paths.reverse();
		return paths;
	}

	/**
	 * Writes the segment `write` makes after segment `tip`, the last this process loaded or wrote: one of what changed since
	 * (`write(false)`), or a whole one that replaces the store (`write(true)`) when the store's last segment is another, or the
	 * store has `compactAt` segments. Returns the new tip, or -1, writing nothing, when another process held the store too long.
	 */
	public static function save(directory:String, tip:Int, compactAt:Int,
			write:Bool->compiler.query.QueryStore.QueryStoreSegment):Int {
		if (!FileSystem.exists(directory))
			FileSystem.createDirectory(directory);
		var release = lock(directory);
		if (release == null)
			return -1;
		try {
			var older = numbers(directory),
				last = older.length == 0 ? 0 : older[older.length - 1];
			var whole = tip == 0 || last != tip || older.length >= compactAt;
			var segment = write(whole),
				target = path(directory, last + 1),
				temporary = target + ".tmp." + Std.string(Std.random(0x3fffffff));
			var output = File.write(temporary, true);
			try {
				segment.writeTo(output);
			} catch (error:haxe.Exception) {
				output.close();
				FileSystem.deleteFile(temporary);
				throw error;
			}
			output.close();
			CompilerDriver.replaceFile(temporary, target);
			if (whole)
				remove(directory, older);
			File.saveContent(haxe.io.Path.join([directory, USED]), "");
			release();
			return last + 1;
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
		try {
			remove(directory, numbers(directory));
		} catch (_:haxe.Exception) {}
		release();
	}

	/**
	 * Removes the stores in `root` other than `current` that nobody read or wrote for `keptSeconds`, then the least recently used
	 * of them while the stores there hold more than `keptBytes`. A store another process holds is left.
	 */
	public static function evict(root:String, current:String, keptSeconds:Float = KEPT_SECONDS,
			keptBytes:Float = KEPT_BYTES):Void {
		var now = Sys.time(), stores:Array<{directory:String, used:Float, bytes:Float}> = [], total = 0.0;
		for (name in FileSystem.readDirectory(root)) {
			var directory = haxe.io.Path.join([root, name]);
			if (!FileSystem.isDirectory(directory))
				continue;
			var used = haxe.io.Path.join([directory, USED]),
				bytes = 0.0;
			for (number in numbers(directory))
				bytes += FileSystem.stat(path(directory, number)).size;
			total += bytes;
			if (directory != current)
				stores.push({
					directory: directory,
					used: FileSystem.exists(used) ? FileSystem.stat(used).mtime.getTime() / 1000 : 0.0,
					bytes: bytes
				});
		}
		stores.sort((left, right) -> left.used < right.used ? -1 : left.used > right.used ? 1 : 0);
		for (store in stores)
			if (now - store.used > keptSeconds || total > keptBytes) {
				#if hl
				var held = acquire(haxe.io.Path.join([store.directory, LOCK]));
				if (held == null)
					continue;
				#end
				try {
					remove(store.directory, numbers(store.directory));
					total -= store.bytes;
				} catch (_:haxe.Exception) {}
				#if hl
				release(held);
				#end
				// The lock's file and the directory go once the lock is released, which Windows requires: a process that took
				// the lock meanwhile finds an empty store.
				try {
					for (name in FileSystem.readDirectory(store.directory))
						FileSystem.deleteFile(haxe.io.Path.join([store.directory, name]));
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

	/** How many segments the store has. */
	public static function count(directory:String):Int
		return numbers(directory).length;

	static function remove(directory:String, numbers:Array<Int>):Void {
		for (number in numbers)
			FileSystem.deleteFile(path(directory, number));
		for (name in FileSystem.readDirectory(directory))
			if (name.indexOf(SUFFIX + ".tmp.") >= 0)
				FileSystem.deleteFile(haxe.io.Path.join([directory, name]));
	}

	/** Takes the store's lock, waiting while another process holds it; returns its release, or null after the wait. */
	static function lock(directory:String):Null<Void->Void> {
		#if hl
		var file = haxe.io.Path.join([directory, LOCK]), deadline = Sys.time() + LOCK_WAIT_SECONDS;
		while (true) {
			var held = acquire(file);
			if (held != null)
				return () -> release(held);
			if (Sys.time() >= deadline)
				return null;
			Sys.sleep(0.01);
		}
		#else
		return () -> {};
		#end
	}

	#if hl
	@:hlNative("haxeon_runtime", "__host_file_lock_acquire")
	static function acquire(path:String):Null<hl.Abstract<"realtime_file_lock">>
		return null;

	@:hlNative("haxeon_runtime", "__host_file_lock_release")
	static function release(lock:hl.Abstract<"realtime_file_lock">):Void {}
	#end

	static function numbers(directory:String):Array<Int> {
		if (!FileSystem.exists(directory) || !FileSystem.isDirectory(directory))
			return [];
		var result:Array<Int> = [];
		for (name in FileSystem.readDirectory(directory))
			if (StringTools.endsWith(name, SUFFIX)) {
				var number = Std.parseInt(name.substr(0, name.length - SUFFIX.length)) ?? 0;
				if (number > 0)
					result.push(number);
			}
		result.sort((left, right) -> left - right);
		return result;
	}

	static function path(directory:String, number:Int):String
		return haxe.io.Path.join([directory, StringTools.lpad(Std.string(number), "0", 8) + SUFFIX]);
}

/** A store's segments as one read gives them, oldest first, and the number of the last. */
typedef StoreSegments = {
	final segments:Array<Bytes>;
	final tip:Int;
}
