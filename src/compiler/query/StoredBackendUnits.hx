package compiler.query;

import compiler.core.WideDigest;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;
import std.bytes.Bytes;

/** A 128-bit process-independent fingerprint of everything a cached backend unit read. */
typedef BackendUnitFingerprint = {
	final first:Int;
	final second:Int;
	final third:Int;
	final fourth:Int;
}

/** One persisted backend unit: its stable key, input fingerprint, 64-bit content digest, and encoded payload bytes. */
typedef StoredBackendUnit = {
	final key:String;
	final fingerprint:BackendUnitFingerprint;
	final digestLow:Int;
	final digestHigh:Int;
	final bytes:Bytes;
}

/**
 * Persisted per-unit backend cache on `QueryDatabase`, using delta-saved, 128-bit fingerprint-verified entries. Each unit is
 * keyed by a process-independent name (module path or function name) and carries a 128-bit `BackendUnitFingerprint`, a 64-bit
 * content digest, and opaque payload bytes. Incremental store segments write only entries added or changed since the previous
 * save; lazy instances defer deserialization until the owning backend actually runs.
 */
class StoredBackendUnits extends QueryKindBase {
	final lazy:Bool;

	/** The format tag of `entries`, or empty before any entries were loaded or recorded. */
	var format = "";

	/** Current entries by key (loaded from the store and/or recorded by builds in this process). */
	var entries:Map<String, StoredBackendUnit> = [];

	/** Format and entry snapshots as last saved to or loaded from the store, for incremental delta writes. */
	var savedFormat = "";

	var savedEntries:Map<String, StoredBackendUnit> = [];

	/** Whether `format` or any entry in `entries` differs from what was last saved to or loaded from the store. */
	var dirty = false;

	public function new(name:String, lazy:Bool = true) {
		super(name);
		this.lazy = lazy;
		keyIdentity = QueryKeyIdentity.unnamed();
		setMemoryClass(Output);
	}

	override public function memoryUsage():QueryMemoryClass.QueryKindMemory {
		var count = 0, bytes = 0;
		for (entry in entries) {
			count++;
			bytes += entry.bytes.length + 64;
		}
		return {
			name: kindName,
			memoryClass: memoryClass,
			declared: memoryClassDeclared,
			persists: persists(),
			entries: count,
			liveEntries: count,
			estimatedBytes: bytes,
			historyBytes: 0,
			scratchBytes: recordedScratchBytes()
		};
	}

	override function supportsLazyLoad():Bool
		return lazy;

	/** Whether a deferred load from a query store is still pending (never accessed yet). */
	public function isPendingLoad():Bool
		return pendingDatabase != null;

	/** The format tag currently held, loading lazily if needed. */
	public function currentFormat():String {
		ensureLoaded();
		return format;
	}

	/** Looks up `key` under `expectedFormat` and returns it only when its 128-bit `fingerprint` matches. */
	public function lookup(expectedFormat:String, key:String,
			fingerprint:BackendUnitFingerprint):Null<StoredBackendUnit> {
		ensureLoaded();
		if (format != expectedFormat)
			return null;
		var entry = entries.get(key);
		if (entry == null || !sameFingerprint(entry.fingerprint, fingerprint))
			return null;
		return entry;
	}

	/** The current entry map under `expectedFormat`, or an empty map when none are held for that format. */
	public function entriesFor(expectedFormat:String):Map<String, StoredBackendUnit> {
		ensureLoaded();
		return format == expectedFormat ? entries : [];
	}

	/** Records the completed build's units for persistence when the store is saved. */
	public function recordUnits(nextFormat:String, nextEntries:Map<String, StoredBackendUnit>):Void {
		ensureLoaded();
		if (nextFormat == "")
			return;
		if (nextFormat != format) {
			format = nextFormat;
			entries = nextEntries;
			dirty = true;
			return;
		}
		var changed = false;
		for (key => entry in nextEntries) {
			var previous = entries.get(key);
			if (previous == null || !sameUnit(previous, entry)) {
				changed = true;
				break;
			}
		}
		if (!changed) {
			var nextCount = 0, currentCount = 0;
			for (_ in nextEntries.keys())
				nextCount++;
			for (_ in entries.keys())
				currentCount++;
			if (nextCount != currentCount)
				changed = true;
		}
		if (changed) {
			entries = nextEntries;
			dirty = true;
		}
	}

	/** `recordUnits` of one unit of the format held, whose other units are as they were. */
	function recordUnit(unit:StoredBackendUnit):Void {
		var previous = entries.get(unit.key);
		if (previous == null || !sameUnit(previous, unit)) {
			entries.set(unit.key, unit);
			dirty = true;
		}
	}

	override function changedSince(since:Int):Bool
		return format != "" && (since == 0 || dirty);

	override function save(output:QueryStoreWriter, since:Int):Void {
		if (format == "" || (since != 0 && !dirty)) {
			output.flag(false);
			return;
		}
		output.flag(true);
		var full = since == 0 || format != savedFormat;
		output.text(format);
		output.flag(full);
		var toWrite:Array<StoredBackendUnit> = [];
		for (key => unit in entries) {
			if (full) {
				toWrite.push(unit);
			} else {
				var saved = savedEntries.get(key);
				if (saved == null || !sameUnit(saved, unit))
					toWrite.push(unit);
			}
		}
		toWrite.sort((a, b) -> std.Comparison.compare(a.key, b.key));
		output.count(toWrite.length);
		for (unit in toWrite) {
			var fp = unit.fingerprint;
			output.text(unit.key);
			output.scalar(fp.first);
			output.scalar(fp.second);
			output.scalar(fp.third);
			output.scalar(fp.fourth);
			output.scalar(unit.digestLow);
			output.scalar(unit.digestHigh);
			output.bytes(unit.bytes);
		}
		if (full) {
			savedFormat = format;
			savedEntries = [for (key => unit in entries) key => unit];
		} else {
			for (unit in toWrite)
				savedEntries.set(unit.key, unit);
		}
		dirty = false;
	}

	override function loadKeys(input:QueryStoreReader):Void {
		loadedMemosAt = input.tell();
	}

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		if (!input.flag())
			return;
		var segFormat = input.text(), full = input.flag(), count = input.count();
		if (full || segFormat != format) {
			format = segFormat;
			entries = [];
			savedEntries = [];
		}
		for (_ in 0...count) {
			var key = input.text(),
				fp:BackendUnitFingerprint = {
					first: input.scalar(),
					second: input.scalar(),
					third: input.scalar(),
					fourth: input.scalar()
				},
				digestLow = input.scalar(),
				digestHigh = input.scalar(),
				bytes = input.bytesInPlace();
			var entry:StoredBackendUnit = {
				key: key,
				fingerprint: fp,
				digestLow: digestLow,
				digestHigh: digestHigh,
				bytes: bytes
			};
			entries.set(key, entry);
			savedEntries.set(key, entry);
		}
		savedFormat = format;
		dirty = false;
	}

	/** Captures a finished `WideDigest` as an immutable 128-bit `BackendUnitFingerprint`. */
	public static inline function fingerprintOf(digest:WideDigest):BackendUnitFingerprint
		return {
			first: digest.first,
			second: digest.second,
			third: digest.third,
			fourth: digest.fourth
		};

	/** Builds a `StoredBackendUnit` with a 64-bit content digest computed over `bytes`. */
	public static function makeUnit(key:String, fingerprint:BackendUnitFingerprint, bytes:Bytes):StoredBackendUnit {
		var digest = new Digest();
		digest.bytes(bytes);
		return {
			key: key,
			fingerprint: fingerprint,
			digestLow: digest.first,
			digestHigh: digest.second,
			bytes: bytes
		};
	}

	public static inline function sameFingerprint(left:BackendUnitFingerprint, right:BackendUnitFingerprint):Bool
		return left.first == right.first && left.second == right.second && left.third == right.third
			&& left.fourth == right.fourth;

	static inline function sameUnit(left:StoredBackendUnit, right:StoredBackendUnit):Bool
		return left.digestLow == right.digestLow && left.digestHigh == right.digestHigh
			&& sameFingerprint(left.fingerprint, right.fingerprint);
}
