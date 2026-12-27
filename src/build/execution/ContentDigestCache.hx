package build.execution;

import haxe.io.Path;
import portable.ContentDigest;
import portable.WideDigest;
import sys.FileSystem;
import sys.io.File;
#if (target.threaded && !eval)
import sys.thread.Mutex;
#end

/** A file's digest, here and in a `DigestStore`. */
typedef DigestEntry = {
	/** size, mtime, ctime, device and inode as of the hash. */
	final signature:String;

	final digest:String;

	/** When the hash started, in seconds since the epoch, read before the bytes were. */
	final hashedAt:Float;
}

private typedef PendingHash = {
	final path:String;
	final key:String;
	final signature:String;
	final modified:Float;
	final changed:Float;
	final hashedAt:Float;
	final size:Int;
	final indices:Array<Int>;
}

private typedef StattedPath = {
	final index:Int;
	final path:String;
	final modified:Float;
	final changed:Float;
	final size:Int;
	final inode:Int;
	final device:Int;
}

/**
 * Content hashes keyed by path. A file is re-hashed whenever its stat signature differs from the one it was hashed with.
 *
 * A cache made for one execution (the default) trusts that signature for its whole life. A persistent cache, kept across the
 * rebuilds of a watch session, must also survive an edit that leaves the signature unchanged: timestamps are whole seconds, so
 * a file rewritten with the same size within a second of being hashed looks untouched. Like git's index, a persistent cache
 * therefore only trusts an entry whose timestamps are older than `racyMarginSeconds` before the hash began; younger ("racily
 * clean") entries are re-hashed on the next lookup, which in practice is the file just saved, once.
 *
 * Behind every cache is a `DigestStore`, which keeps the digests of settled files (by the same rule) across processes: a file
 * this cache has not hashed yet is looked up there before it is read.
 */
class ContentDigestCache {
	final entries:Map<String, DigestEntry> = [];
	final persistent:Bool;
	final store:DigestStore;
	#if (target.threaded && !eval)
	final mutex = new Mutex();
	#end

	/** Covers one-second timestamp resolution plus clock skew between this machine and a network drive. */
	public var racyMarginSeconds = 3.0;

	/** Seconds since the epoch; replaceable so a test can age files without waiting. */
	public var clock:() -> Float = Sys.time;

	/** Files read and hashed so far. */
	public var hashes(default, null) = 0;

	/** `store` defaults to the user's (`DigestStore.shared`). */
	public function new(persistent:Bool = false, ?store:DigestStore) {
		this.persistent = persistent;
		this.store = store == null ? DigestStore.shared() : store;
	}

	/** Writes the store behind this cache back, when it gained digests worth keeping. */
	public function save():Void
		store.save();

	#if (target.threaded && !eval)
	static inline final MAX_GLOBAL_PREFETCH_THREADS = 8;
	static final prefetchSlotMutex = new Mutex();
	static var activePrefetchThreads = 0;

	static function reservePrefetchSlots(requested:Int):Int {
		prefetchSlotMutex.acquire();
		var available = MAX_GLOBAL_PREFETCH_THREADS - activePrefetchThreads,
			granted = available <= 0 ? 0 : (requested < available ? requested : available);
		activePrefetchThreads += granted;
		prefetchSlotMutex.release();
		return granted;
	}

	static function releasePrefetchSlots(count:Int):Void {
		if (count <= 0)
			return;
		prefetchSlotMutex.acquire();
		activePrefetchThreads -= count;
		prefetchSlotMutex.release();
	}
	#end

	/**
	 * The lock covers the lookups and the bookkeeping, not the read and the hash: threads hashing different files (an action's
	 * fingerprint and another action's outputs) run side by side. Two threads that miss on the same file both hash it, and
	 * record the same digest.
	 */
	public function file(path:String):String {
		// Capture the timestamp before `stat()` so a modification between `stat()` and reading the bytes cannot look settled.
		var hashedAt = clock(),
			// The path is the identity (Windows reports inode 0). A relative one is resolved against the current directory, which a
			// long-lived process may change; absolute paths, the common case, skip that syscall.
			stat = FileSystem.stat(path),
			key = Path.isAbsolute(path) ? path : FileSystem.fullPath(path),
			modified = stat.mtime.getTime(),
			changed = stat.ctime.getTime(),
			signature = stat.dev + ":" + stat.ino + ":" + stat.size + ":" + modified + ":" + changed;
		acquire();
		try {
			var entry = entries.get(key);
			if (entry != null && entry.signature == signature
				&& (!persistent || settledTimes(modified, changed, entry.hashedAt)))
				return release(entry.digest);
			var stored = store.find(key, signature, modified, changed, racyMarginSeconds);
			if (stored != null) {
				entries.set(key, stored);
				return release(stored.digest);
			}
		} catch (error:haxe.Exception) {
			unlock();
			throw error;
		}
		unlock();
		var digest = ContentDigest.makeHex(File.getBytes(path));
		acquire();
		try {
			hashes++;
			entries.set(key, {signature: signature, digest: digest, hashedAt: hashedAt});
			store.record(key, signature, modified, changed, digest, hashedAt, racyMarginSeconds);
		} catch (error:haxe.Exception) {
			unlock();
			throw error;
		}
		return release(digest);
	}

	/**
	 * Resolves the digests of `paths` in one `stat()` per file: cache and store hits return immediately without spawning
	 * threads, and only uncached misses are hashed in parallel up to the process-wide `MAX_GLOBAL_PREFETCH_THREADS` cap.
	 * Any path that cannot be stat'd or read is left `null` for the caller's `file()` call to report.
	 */
	public function resolveAll(paths:Array<String>, threads:Int = 8):Array<Null<String>> {
		// Capture the timestamp once before stat'ing: strictly earlier than every read, saving one syscall per file.
		var hashedAt = clock();
		return resolve(paths.length, statAll(paths), hashedAt, threads).digests;
	}

	/**
	 * What `make` works out from the contents of `paths` (their digests, in order, null for one that cannot be read) and `inputs`,
	 * which must name everything else it depends on: a digest of 32 bytes in hexadecimal. It is kept under `key`, here and in the
	 * store, as a file's digest is and by the same rule: while no file's stat signature changed, it costs one `stat()` per file and
	 * one lookup. It is kept only when every file had settled before its own hash began, so a file read while still young never
	 * hides behind it.
	 *
	 * When it is not kept, `decide` is asked first, given the index of the file changed last and its digest: an answer that needs
	 * no other file is returned as it is, so the edit of one file among a thousand looks up the one. It is not kept.
	 */
	public function derived(key:String, inputs:String, paths:Array<String>,
			make:(digests:Array<Null<String>>) -> String,
			?decide:(index:Int, digest:String) -> Null<String>):String {
		var hashedAt = clock(), statted = statAll(paths);
		if (statted.length != paths.length)
			return make(resolve(paths.length, statted, hashedAt, 8).digests);
		var modified = 0.0, changed = 0.0, last = -1, digest = new WideDigest();
		digest.string(inputs);
		for (item in statted) {
			digest.string(item.path);
			digest.int(item.size);
			digest.int(item.inode);
			digest.int(item.device);
			// Whole seconds, as `stat` gives them.
			digest.int(Std.int(item.modified / 1000.0));
			digest.int(Std.int(item.changed / 1000.0));
			if (item.modified > modified)
				modified = item.modified;
			// Every write moves this one, whatever the writer sets the other to.
			if (item.changed > changed) {
				changed = item.changed;
				last = item.index;
			}
		}
		digest.finish();
		var signature = 'derived:${digest.first}:${digest.second}:${digest.third}:${digest.fourth}';
		acquire();
		try {
			var entry = entries.get(key);
			if (entry == null || entry.signature != signature || !settledTimes(modified, changed, entry.hashedAt)) {
				entry = store.find(key, signature, modified, changed, racyMarginSeconds);
				if (entry != null)
					entries.set(key, entry);
			}
			if (entry != null)
				return release(entry.digest);
		} catch (error:haxe.Exception) {
			unlock();
			throw error;
		}
		unlock();
		if (decide != null && last >= 0) {
			var decided = decide(last, file(paths[last]));
			if (decided != null)
				return decided;
		}
		var found = resolve(paths.length, statted, hashedAt, 8), made = make(found.digests);
		if (found.settled && settledTimes(modified, changed, hashedAt)) {
			acquire();
			try {
				entries.set(key, {signature: signature, digest: made, hashedAt: hashedAt});
				store.record(key, signature, modified, changed, made, hashedAt, racyMarginSeconds);
			} catch (error:haxe.Exception) {
				unlock();
				throw error;
			}
			unlock();
		}
		return made;
	}

	/** The files among `paths` that can be stat'd, with what their signatures are made of. */
	static function statAll(paths:Array<String>):Array<StattedPath> {
		var statted:Array<StattedPath> = [];
		for (index in 0...paths.length)
			try {
				var path = paths[index], stat = FileSystem.stat(path);
				statted.push({
					index: index,
					path: path,
					modified: stat.mtime.getTime(),
					changed: stat.ctime.getTime(),
					size: stat.size,
					inode: stat.ino,
					device: stat.dev
				});
			} catch (_:haxe.Exception) {}
		return statted;
	}

	/**
	 * The digests of the `statted` files among `count` paths, by index, stat'd after `hashedAt`; and whether all were found and
	 * had settled before their hashes began.
	 */
	function resolve(count:Int, statted:Array<StattedPath>, hashedAt:Float, threads:Int):{
		digests:Array<Null<String>>,
		settled:Bool
	} {
		var resolved:Array<Null<String>> = [for (_ in 0...count)(null:Null<String>)], settled = statted.length == count;
		if (statted.length == 0)
			return {digests: resolved, settled: settled};
		var misses:Array<PendingHash> = [],
			missByKey:Map<String, PendingHash> = [],
			totalMissBytes = 0.0;
		acquire();
		var storeLocked = false;
		try {
			store.lockBatch();
			storeLocked = true;
			for (item in statted) {
				var path = item.path,
					key = Path.isAbsolute(path) ? path : FileSystem.fullPath(path),
					signature = item.device + ":" + item.inode + ":" + item.size + ":" + item.modified + ":"
						+ item.changed,
					entry = entries.get(key),
					hit:Null<String> = null;
				if (entry != null && entry.signature == signature
					&& (!persistent || settledTimes(item.modified, item.changed, entry.hashedAt))) {
					hit = entry.digest;
					if (!settledTimes(item.modified, item.changed, entry.hashedAt))
						settled = false;
				} else {
					var stored = store.findLocked(key, signature, item.modified, item.changed, racyMarginSeconds);
					if (stored != null) {
						entries.set(key, stored);
						hit = stored.digest;
					}
				}
				if (hit != null)
					resolved[item.index] = hit;
				else {
					var existing = missByKey.get(key);
					if (existing != null)
						existing.indices.push(item.index);
					else {
						var pending:PendingHash = {
							path: path,
							key: key,
							signature: signature,
							modified: item.modified,
							changed: item.changed,
							hashedAt: hashedAt,
							size: item.size,
							indices: [item.index]
						};
						missByKey.set(key, pending);
						misses.push(pending);
						totalMissBytes += item.size;
					}
				}
			}
		} catch (error:haxe.Exception) {
			if (storeLocked)
				store.unlockBatch();
			unlock();
			throw error;
		}
		store.unlockBatch();
		unlock();
		if (misses.length == 0)
			return {digests: resolved, settled: settled};
		var missDigests:Array<Null<String>> = [for (_ in 0...misses.length)(null:Null<String>)];
		var hashedInParallel = false;
		#if (target.threaded && !eval)
		// Parallelize when there are many files or enough bytes to outweigh thread startup.
		var byCount = Std.int(misses.length / 16),
			byBytes = totalMissBytes >= 512.0 * 1024.0 ? Std.int((totalMissBytes + 256.0 * 1024.0 - 1.0)
				/ (256.0 * 1024.0)) : 0,
			readers = byCount > byBytes ? byCount : byBytes;
		if (readers > misses.length)
			readers = misses.length;
		if (readers > threads)
			readers = threads;
		if (readers >= 2) {
			var granted = reservePrefetchSlots(readers);
			if (granted >= 2) {
				// Schedule the largest files first (LPT) so one large binary does not straggle at the end of the wave.
				var order = [for (i in 0...misses.length) i];
				order.sort((left, right) -> misses[right].size - misses[left].size);
				var next = 0, claim = new Mutex(), finished = new sys.thread.Lock(), spawned = 0;
				for (_ in 0...granted) {
					try {
						sys.thread.Thread.create(() -> {
							try {
								while (true) {
									claim.acquire();
									var slot = next++;
									claim.release();
									if (slot >= order.length)
										break;
									var item = order[slot];
									try
										missDigests[item] = ContentDigest.makeHex(File.getBytes(misses[item].path))
									catch (_:haxe.Exception) {}
								}
							} catch (_:haxe.Exception) {}
							finished.release();
						});
						spawned++;
					} catch (_:haxe.Exception) {
						break;
					}
				}
				if (spawned < granted)
					releasePrefetchSlots(granted - spawned);
				if (spawned > 0) {
					for (_ in 0...spawned)
						finished.wait();
					releasePrefetchSlots(spawned);
					hashedInParallel = true;
				}
			} else if (granted > 0)
				releasePrefetchSlots(granted);
		}
		#end
		if (!hashedInParallel) {
			for (i in 0...misses.length)
				try
					missDigests[i] = ContentDigest.makeHex(File.getBytes(misses[i].path))
				catch (_:haxe.Exception) {}
		}
		// Record every hashed miss in original deterministic order under a single lock acquisition.
		acquire();
		storeLocked = false;
		try {
			store.lockBatch();
			storeLocked = true;
			for (i in 0...misses.length) {
				var digest = missDigests[i];
				if (digest == null) {
					settled = false;
					continue;
				}
				var resolvedDigest:String = digest;
				var miss = misses[i];
				if (!settledTimes(miss.modified, miss.changed, miss.hashedAt))
					settled = false;
				hashes++;
				entries.set(miss.key, {signature: miss.signature, digest: resolvedDigest, hashedAt: miss.hashedAt});
				store.recordLocked(miss.key, miss.signature, miss.modified, miss.changed, resolvedDigest,
					miss.hashedAt, racyMarginSeconds);
				for (index in miss.indices)
					resolved[index] = resolvedDigest;
			}
		} catch (error:haxe.Exception) {
			if (storeLocked)
				store.unlockBatch();
			unlock();
			throw error;
		}
		store.unlockBatch();
		unlock();
		return {digests: resolved, settled: settled};
	}

	/**
	 * Takes the digests of uncached `paths` with up to `threads` files read at once (bounded globally across the process), so
	 * that `file` finds them here afterwards. Without threads this does nothing.
	 */
	public function prefetch(paths:Array<String>, threads:Int = 8):Void {
		#if (target.threaded && !eval)
		resolveAll(paths, threads);
		#end
	}

	inline function unlock():Void {
		#if (target.threaded && !eval)
		mutex.release();
		#end
	}

	inline function acquire():Void {
		#if (target.threaded && !eval)
		mutex.acquire();
		#end
	}

	/** Neither timestamp is within the margin of the hash, so a later same-size edit could not have hidden behind it. */
	inline function settledTimes(modified:Float, changed:Float, hashedAt:Float):Bool {
		var limit = (hashedAt - racyMarginSeconds) * 1000.0;
		return modified <= limit && changed <= limit;
	}

	inline function release(digest:String):String {
		#if (target.threaded && !eval)
		mutex.release();
		#end
		return digest;
	}
}
