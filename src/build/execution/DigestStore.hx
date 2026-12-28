package build.execution;

import build.execution.ContentDigestCache.DigestEntry;
import compiler.core.WideDigest;
import haxe.io.Bytes;
import platform.UserCache;
import sys.io.File;
#if (target.threaded && !eval)
import sys.thread.Mutex;
#end

/**
 * Content digests kept on disk across processes, behind every `ContentDigestCache`, so a build does not read and hash the files
 * an earlier one already did: above all the compiler's own inputs (the checked-in compiler and the compiler's sources), which every
 * project's build fingerprints. One store per user, under the build cache (`~/.haxeon/cache/file-digests`), keyed by
 * absolute path, so every project and checkout shares it.
 *
 * An entry is the file's stat signature (device, inode, size, modification and status change times), the digest of its bytes and
 * when the hash began. It is kept, and served, only when both times are older than `ContentDigestCache.racyMarginSeconds` before
 * the hash began, the rule a persistent `ContentDigestCache` follows: timestamps are whole seconds, so only a file that had not
 * changed for a while when it was read cannot hide a later same-size edit behind an unchanged signature. A file just saved is
 * hashed again by each process until it settles. An edit that puts the modification time back still changes the status change
 * time, which no write can preserve.
 *
 * Every command looks up the few files it builds from among those of every project, so the file is searched as it was read and no
 * entry is decoded but the ones found: after `HEADER` come records of one size, in the order of their paths' digests. A record holds
 * the 128-bit digests of the path and of the stat signature, which stand for them, when the hash began, and the content's digest.
 *
 * A process reads the file once, on its first lookup, and writes it back (`save`) only when it hashed something worth keeping,
 * under a name of its own and renamed into place, so concurrent processes never see a partial file; the last to save wins, which
 * at worst costs another process's new entries a hash next time. A save drops the entries the process neither used nor made once
 * they are older than `RETAIN_SECONDS`, and at more than `MAX_ENTRIES` keeps the newest `KEPT_ENTRIES`: test runs make projects in
 * the temporary directory by the thousand, and their files are gone long before they age out.
 */
class DigestStore {
	/** The file's first bytes: its name and format. Raise the number when a record or what its digests are made of changes. */
	static inline final HEADER = "HXDIGST2";

	static inline final HEADER_BYTES = 8;

	/** A record: the path's digest (16 bytes), the signature's (16), when the hash began (8, a double) and the content's digest (32). */
	static inline final RECORD_BYTES = 72;

	static inline final SIGNATURE_AT = 16;
	static inline final HASHED_AT = 32;
	static inline final DIGEST_AT = 40;
	static inline final DIGEST_BYTES = 32;

	static inline final RETAIN_SECONDS = 30 * 24 * 3600.0;

	/** Enough for several checkouts of a large project and its dependencies. */
	static inline final MAX_ENTRIES = 60000;

	/** What a save keeps of more than `MAX_ENTRIES`: fewer, so the next saves need not choose again. */
	static inline final KEPT_ENTRIES = 45000;

	static var sharedStore:Null<DigestStore> = null;
	#if (target.threaded && !eval)
	static final sharedMutex = new Mutex();
	#end

	final path:String;

	/** The file's bytes, read on the first lookup; null before, and no records when it is missing or no digest store. */
	var stored:Null<Bytes> = null;

	/** The records of `stored`. */
	var storedCount = 0;

	/** One byte for each record of `stored`: whether this process used it, which keeps it whatever its age. */
	var used = Bytes.alloc(0);

	/** The entries this process made, by path. */
	final made:Map<String, DigestEntry> = [];

	final digest = new WideDigest();
	var dirty = false;
	#if (target.threaded && !eval)
	final mutex = new Mutex();
	#end

	/** Seconds since the epoch, for dropping old entries; replaceable so a test can age the store. */
	public var clock:() -> Float = Sys.time;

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
		return UserCache.directory("file-digests", "HAXEON_DIGEST_STORE");

	/**
	 * The digest of the file at `key` (an absolute path) when its stat signature is `signature`, stored by a hash that began at
	 * least `marginSeconds` after both its times (`modified` and `changed`, in milliseconds), else null.
	 */
	public function find(key:String, signature:String, modified:Float, changed:Float,
			marginSeconds:Float):Null<DigestEntry> {
		lock();
		try {
			var entry = findLocked(key, signature, modified, changed, marginSeconds);
			unlock();
			return entry;
		} catch (error:haxe.Exception) {
			unlock();
			throw error;
		}
	}

	/** Keeps a digest this process made, when the file had settled before the hash began (`hashedAt`, in seconds). */
	public function record(key:String, signature:String, modified:Float, changed:Float, digest:String, hashedAt:Float,
			marginSeconds:Float):Void {
		lock();
		try {
			recordLocked(key, signature, modified, changed, digest, hashedAt, marginSeconds);
		} catch (error:haxe.Exception) {
			unlock();
			throw error;
		}
		unlock();
	}

	/** Acquires the store's lock for a batch of lookups or records; must be paired with `unlockBatch`. */
	@:allow(build.execution.ContentDigestCache)
	inline function lockBatch():Void
		lock();

	/** Releases the lock acquired by `lockBatch`. */
	@:allow(build.execution.ContentDigestCache)
	inline function unlockBatch():Void
		unlock();

	@:allow(build.execution.ContentDigestCache)
	function findLocked(key:String, signature:String, modified:Float, changed:Float,
			marginSeconds:Float):Null<DigestEntry> {
		var own = made.get(key);
		if (own != null)
			return own.signature == signature && settled(modified, changed, own.hashedAt, marginSeconds) ? own : null;
		var records = loaded(), index = recordOf(records, key);
		if (index < 0)
			return null;
		var at = HEADER_BYTES + index * RECORD_BYTES, hashedAt = records.getDouble(at + HASHED_AT);
		digest.string(signature);
		digest.finish();
		if (compareDigest(records, at + SIGNATURE_AT) != 0 || !settled(modified, changed, hashedAt, marginSeconds))
			return null;
		used.set(index, 1);
		return {
			signature: signature,
			digest: records.sub(at + DIGEST_AT, DIGEST_BYTES).toHex(),
			hashedAt: hashedAt
		};
	}

	@:allow(build.execution.ContentDigestCache)
	function recordLocked(key:String, signature:String, modified:Float, changed:Float, digest:String, hashedAt:Float,
			marginSeconds:Float):Void {
		if (!settled(modified, changed, hashedAt, marginSeconds))
			return;
		made.set(key, {signature: signature, digest: digest, hashedAt: hashedAt});
		dirty = true;
	}

	/** The record of the path `key` in `records`, or -1. */
	function recordOf(records:Bytes, key:String):Int {
		digest.string(key);
		digest.finish();
		var low = 0, high = storedCount - 1;
		while (low <= high) {
			var middle = (low + high) >> 1, order = compareDigest(records, HEADER_BYTES + middle * RECORD_BYTES);
			if (order == 0)
				return middle;
			if (order < 0)
				high = middle - 1;
			else
				low = middle + 1;
		}
		return -1;
	}

	/** How the value just digested compares with the 128-bit digest at `at` of `records`: the order the records are in. */
	function compareDigest(records:Bytes, at:Int):Int {
		var order = compareLane(digest.first, records.getInt32(at));
		if (order == 0)
			order = compareLane(digest.second, records.getInt32(at + 4));
		if (order == 0)
			order = compareLane(digest.third, records.getInt32(at + 8));
		return order == 0 ? compareLane(digest.fourth, records.getInt32(at + 12)) : order;
	}

	static function compareRecords(left:Bytes, leftAt:Int, right:Bytes, rightAt:Int):Int {
		for (lane in 0...4) {
			var order = compareLane(left.getInt32(leftAt + lane * 4), right.getInt32(rightAt + lane * 4));
			if (order != 0)
				return order;
		}
		return 0;
	}

	static inline function compareLane(left:Int, right:Int):Int
		return left < right ? -1 : (left > right ? 1 : 0);

	/** Writes the store back when this process added to it; a failure leaves the file as it was. */
	public function save():Void {
		lock();
		var content:Bytes;
		try {
			if (!dirty) {
				unlock();
				return;
			}
			dirty = false;
			content = merged(loaded());
		} catch (error:haxe.Exception) {
			unlock();
			throw error;
		}
		unlock();
		try
			AtomicFile.writeBytes(path, content)
		catch (_:haxe.Exception) {}
	}

	/** The file a save writes: the entries this process made, and the stored ones it used or that are young enough, in order. */
	function merged(records:Bytes):Bytes {
		var own = madeRecords();
		var oldest = clock() - RETAIN_SECONDS, kept = countKept(records, oldest);
		if (own.length + kept > MAX_ENTRIES) {
			// The newest of what is stored, by the time of the last one that still fits.
			var times = [
				for (index in 0...storedCount)
					records.getDouble(HEADER_BYTES + index * RECORD_BYTES + HASHED_AT)
			];
			times.sort((left, right) -> left < right ? 1 : (left > right ? -1 : 0));
			var room = KEPT_ENTRIES - own.length;
			oldest = Math.max(oldest,
				room < 1 ? Math.POSITIVE_INFINITY : times[room < times.length ? room - 1 : times.length - 1]);
			kept = countKept(records, oldest);
		}
		var output = Bytes.alloc(HEADER_BYTES + (own.length + kept) * RECORD_BYTES), at = HEADER_BYTES, next = 0;
		output.blit(0, Bytes.ofString(HEADER), 0, HEADER_BYTES);
		for (index in 0...storedCount) {
			var from = HEADER_BYTES + index * RECORD_BYTES, order = 1;
			while (next < own.length && (order = compareRecords(own[next], 0, records, from)) < 0) {
				output.blit(at, own[next++], 0, RECORD_BYTES);
				at += RECORD_BYTES;
			}
			// A path this process hashed again takes its record's place.
			if ((next < own.length && order == 0) || !keeps(records, index, oldest))
				continue;
			output.blit(at, records, from, RECORD_BYTES);
			at += RECORD_BYTES;
		}
		while (next < own.length) {
			output.blit(at, own[next++], 0, RECORD_BYTES);
			at += RECORD_BYTES;
		}
		return at == output.length ? output : output.sub(0, at);
	}

	/** The entries this process made as records, in the file's order. */
	function madeRecords():Array<Bytes> {
		var result:Array<Bytes> = [];
		for (key => entry in made) {
			var record = Bytes.alloc(RECORD_BYTES);
			digest.string(key);
			setDigest(record, 0);
			digest.string(entry.signature);
			setDigest(record, SIGNATURE_AT);
			record.setDouble(HASHED_AT, entry.hashedAt);
			record.blit(DIGEST_AT, Bytes.ofHex(entry.digest), 0, DIGEST_BYTES);
			result.push(record);
		}
		result.sort((left, right) -> compareRecords(left, 0, right, 0));
		return result;
	}

	/** Ends the value being digested and writes its digest at `at` of `record`. */
	function setDigest(record:Bytes, at:Int):Void {
		digest.finish();
		record.setInt32(at, digest.first);
		record.setInt32(at + 4, digest.second);
		record.setInt32(at + 8, digest.third);
		record.setInt32(at + 12, digest.fourth);
	}

	/** Whether a save keeps the stored record `index`: this process used it, or it was hashed at `oldest` or later. */
	inline function keeps(records:Bytes, index:Int, oldest:Float):Bool
		return used.get(index) != 0 || records.getDouble(HEADER_BYTES + index * RECORD_BYTES + HASHED_AT) >= oldest;

	function countKept(records:Bytes, oldest:Float):Int {
		var count = 0;
		for (index in 0...storedCount)
			if (keeps(records, index, oldest))
				count++;
		return count;
	}

	/** The file's bytes, read on first use; a missing or unreadable file, or one of another format, is an empty store. */
	function loaded():Bytes {
		var current = stored;
		if (current != null)
			return current;
		var read:Null<Bytes> = try File.getBytes(path) catch (_:haxe.Exception) null;
		var records = (read != null && read.length >= HEADER_BYTES && (read.length - HEADER_BYTES) % RECORD_BYTES == 0
			&& read.getString(0, HEADER_BYTES) == HEADER) ? read : Bytes.alloc(HEADER_BYTES);
		stored = records;
		storedCount = Std.int((records.length - HEADER_BYTES) / RECORD_BYTES);
		used = Bytes.alloc(storedCount);
		return records;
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
