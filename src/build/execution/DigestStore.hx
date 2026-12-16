package build.execution;

import build.execution.ContentDigestCache.DigestEntry;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
#if (target.threaded && !eval)
import sys.thread.Mutex;
#end

/**
 * Content digests kept on disk across processes, behind every `ContentDigestCache`, so a build does not read and hash the files
 * an earlier one already did: above all the compiler's own inputs (the pinned Haxe and the compiler's sources), which every
 * project's build fingerprints. One store per user, under the build cache (`~/.haxeon/cache/content-digests`), keyed by
 * absolute path, so every project and checkout shares it.
 *
 * An entry is the file's stat signature (device, inode, size, modification and status change times), the digest of its bytes and
 * when the hash began. It is kept, and served, only when both times are older than `ContentDigestCache.racyMarginSeconds` before
 * the hash began, the rule a persistent `ContentDigestCache` follows: timestamps are whole seconds, so only a file that had not
 * changed for a while when it was read cannot hide a later same-size edit behind an unchanged signature. A file just saved is
 * hashed again by each process until it settles. An edit that puts the modification time back still changes the status change
 * time, which no write can preserve.
 *
 * A process reads the file once, on its first lookup, and writes it back (`save`) only when it hashed something worth keeping,
 * under a name of its own and renamed into place, so concurrent processes never see a partial file; the last to save wins, which
 * at worst costs another process's new entries a hash next time. A save drops the entries the process neither used nor made once
 * they are older than `RETAIN_SECONDS`, and keeps at most `MAX_ENTRIES`, the newest first: test runs make projects in the temporary
 * directory by the thousand, and their files are gone long before they age out.
 */
@:nullSafety(Strict)
class DigestStore {
	static inline final HEADER = "haxeon-content-digests 1";

	static inline final RETAIN_SECONDS = 30 * 24 * 3600.0;

	/** Enough for several checkouts of a large project and its dependencies. */
	static inline final MAX_ENTRIES = 60000;

	static var sharedStore:Null<DigestStore> = null;
	#if (target.threaded && !eval)
	static final sharedMutex = new Mutex();
	#end

	final path:String;
	var entries:Null<Map<String, DigestEntry>> = null;
	final used:Map<String, Bool> = [];
	var dirty = false;
	#if (target.threaded && !eval)
	final mutex = new Mutex();
	#end

	/** Seconds since the epoch, for dropping old entries; replaceable so a test can age the store. */
	public var clock:Void->Float = Sys.time;

	public function new(path:String) {
		this.path = path;
	}

	/**
	 * This user's store, made on first use and shared by the whole process. `HAXEON_DIGEST_STORE` names another file, for a
	 * measurement (scripts/perf-guard.py) that must not depend on, or change, what the user's builds have stored.
	 */
	public static function shared():DigestStore {
		#if (target.threaded && !eval)
		sharedMutex.acquire();
		#end
		if (sharedStore == null)
			sharedStore = new DigestStore(sharedPath());
		var store = sharedStore;
		#if (target.threaded && !eval)
		sharedMutex.release();
		#end
		return store;
	}

	/** Writes the process's store back, when it has one with something new; a build calls it when it ends. */
	public static function saveShared():Void {
		var store = sharedStore;
		if (store != null)
			store.save();
	}

	static function sharedPath():String
		return build.UserCache.directory("content-digests", "HAXEON_DIGEST_STORE");

	/**
	 * The digest of the file at `key` (an absolute path) when its stat signature is `signature`, stored by a hash that began at
	 * least `marginSeconds` after both its times (`modified` and `changed`, in milliseconds), else null.
	 */
	public function find(key:String, signature:String, modified:Float, changed:Float,
			marginSeconds:Float):Null<DigestEntry> {
		lock();
		try {
			var entry = findLocked(loaded(), key, signature, modified, changed, marginSeconds);
			unlock();
			return entry;
		} catch (error:Dynamic) {
			unlock();
			throw error;
		}
	}

	/** Keeps a digest this process made, when the file had settled before the hash began (`hashedAt`, in seconds). */
	public function record(key:String, signature:String, modified:Float, changed:Float, digest:String, hashedAt:Float,
			marginSeconds:Float):Void {
		hashedAt = Math.ffloor(hashedAt * 1000.0) / 1000.0;
		if (!settled(modified, changed, hashedAt, marginSeconds) || key.indexOf("\n") >= 0)
			return;
		lock();
		try {
			recordLocked(loaded(), key, signature, modified, changed, digest, hashedAt, marginSeconds);
		} catch (error:Dynamic) {
			unlock();
			throw error;
		}
		unlock();
	}

	/** Acquires the store's lock for a batch of lookups or records; must be paired with `unlockBatch`. */
	@:allow(build.execution.ContentDigestCache)
	function lockBatch():Map<String, DigestEntry> {
		lock();
		try {
			return loaded();
		} catch (error:Dynamic) {
			unlock();
			throw error;
		}
	}

	/** Releases the lock acquired by `lockBatch`. */
	@:allow(build.execution.ContentDigestCache)
	inline function unlockBatch():Void
		unlock();

	@:allow(build.execution.ContentDigestCache)
	function findLocked(current:Map<String, DigestEntry>, key:String, signature:String, modified:Float, changed:Float,
			marginSeconds:Float):Null<DigestEntry> {
		var entry = current.get(key);
		if (entry == null || entry.signature != signature
			|| !settled(modified, changed, entry.hashedAt, marginSeconds))
			return null;
		used.set(key, true);
		return entry;
	}

	@:allow(build.execution.ContentDigestCache)
	function recordLocked(current:Map<String, DigestEntry>, key:String, signature:String, modified:Float,
			changed:Float, digest:String, hashedAt:Float, marginSeconds:Float):Void {
		hashedAt = Math.ffloor(hashedAt * 1000.0) / 1000.0;
		if (!settled(modified, changed, hashedAt, marginSeconds) || key.indexOf("\n") >= 0)
			return;
		current.set(key, {signature: signature, digest: digest, hashedAt: hashedAt});
		used.set(key, true);
		dirty = true;
	}

	/** The entries a save keeps: those this process used, then the newest of those younger than `oldest`, up to `MAX_ENTRIES`. */
	function keptEntries(current:Map<String, DigestEntry>, oldest:Float):Array<KeptDigest> {
		var kept:Array<KeptDigest> = [], others:Array<KeptDigest> = [];
		for (key => entry in current)
			if (used.exists(key))
				kept.push({key: key, entry: entry});
			else if (entry.hashedAt >= oldest)
				others.push({key: key, entry: entry});
		if (kept.length + others.length > MAX_ENTRIES)
			others.sort((left, right) -> Reflect.compare(right.entry.hashedAt, left.entry.hashedAt));
		for (other in others)
			if (kept.length < MAX_ENTRIES)
				kept.push(other);
		return kept;
	}

	/** Writes the store back when this process added to it; a failure leaves the file as it was. */
	public function save():Void {
		lock();
		var text = new StringBuf();
		try {
			var current = entries;
			if (!dirty || current == null) {
				unlock();
				return;
			}
			dirty = false;
			var oldest = clock() - RETAIN_SECONDS;
			text.add(HEADER);
			text.add("\n");
			for (kept in keptEntries(current, oldest)) {
				var entry = kept.entry, key = kept.key;
				text.add(entry.digest);
				text.add("\t");
				text.add(haxe.Int64.toStr(haxe.Int64.fromFloat(Math.fround(entry.hashedAt * 1000.0))));
				text.add("\t");
				text.add(entry.signature);
				text.add("\t");
				text.add(key);
				text.add("\n");
			}
		} catch (error:Dynamic) {
			unlock();
			throw error;
		}
		unlock();
		var temporary = path + ".tmp." + Std.random(1000000000);
		try {
			Directories.ensure(Path.directory(path));
			File.saveContent(temporary, text.toString());
			if (Sys.systemName() == "Windows" && FileSystem.exists(path))
				try FileSystem.deleteFile(path) catch (_:Dynamic) {}
			FileSystem.rename(temporary, path);
		} catch (_:Dynamic) {
			try
				FileSystem.deleteFile(temporary)
			catch (_:Dynamic) {}
		}
	}

	/** The entries, read from the file on first use; a missing or unreadable file is an empty store. */
	function loaded():Map<String, DigestEntry> {
		var current = entries;
		if (current != null)
			return current;
		var result = new Map<String, DigestEntry>();
		entries = result;
		var text:Null<String> = try File.getContent(path) catch (_:Dynamic) null;
		if (text == null || !StringTools.startsWith(text, HEADER + "\n"))
			return result;
		// One line at a time, scanning tabs in place: the file holds tens of thousands of entries.
		var start = HEADER.length + 1, length = text.length;
		while (start < length) {
			var end = text.indexOf("\n", start);
			if (end < 0)
				end = length;
			var tab1 = text.indexOf("\t", start);
			if (tab1 < 0 || tab1 >= end) {
				start = end + 1;
				continue;
			}
			var tab2 = text.indexOf("\t", tab1 + 1);
			if (tab2 < 0 || tab2 >= end) {
				start = end + 1;
				continue;
			}
			var tab3 = text.indexOf("\t", tab2 + 1);
			if (tab3 < 0 || tab3 >= end) {
				start = end + 1;
				continue;
			}
			var milliseconds = Std.parseFloat(text.substring(tab1 + 1, tab2));
			if (!Math.isNaN(milliseconds))
				// The path is last, so one with a tab in it is kept intact.
				result.set(text.substring(tab3 + 1, end), {
					digest: text.substring(start, tab1),
					hashedAt: milliseconds / 1000.0,
					signature: text.substring(tab2 + 1, tab3)
				});
			start = end + 1;
		}
		return result;
	}

	static inline function settled(modified:Float, changed:Float, hashedAt:Float, marginSeconds:Float):Bool {
		var limit = (hashedAt - marginSeconds) * 1000.0;
		return modified <= limit && changed <= limit;
	}

	inline function lock():Void {
		#if (target.threaded && !eval)
		mutex.acquire();
		#end
	}

	inline function unlock():Void {
		#if (target.threaded && !eval)
		mutex.release();
		#end
	}
}

/** An entry a save writes back, with its path. */
private typedef KeptDigest = {
	final key:String;
	final entry:DigestEntry;
}
