package compiler.backend.hl.persistence;

import compiler.backend.hl.HlSectionWriter.HlSectionCache;
import compiler.backend.hl.HlSectionWriter.HlSectionEntry;
import compiler.backend.hl.HlSectionWriter.HlSectionFingerprint;
import compiler.backend.hl.HlSectionWriter.HlStoredSection;
import compiler.core.InternalError;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.StoredBackendUnits;
import std.text.Format;

/**
 * The encoded HashLink module sections of the last plain build, as a query store keeps them across restarts (ADR 0025,
 * Slice C3). Thin adapter over `StoredBackendUnits` keyed by module path with a 128-bit `HlSectionFingerprint`, content
 * digest, and compressed section bytes.
 */
class StoredHlSections extends StoredBackendUnits {
	public static inline final KIND = "hl-sections";

	/**
	 * The paths and sections of the cache last recorded, which `entries` hold: a cache with the same list of paths differs from
	 * them only in the sections that are other objects. Null before one, and after a store's segment replaced entries.
	 */
	var recordedPaths:Null<Array<String>> = null;

	var recordedSections:Array<HlSectionEntry> = [];

	public function new() {
		super(KIND, false);
	}

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		recordedPaths = null;
		super.loadMemos(input, load);
	}

	/** An `HlSectionCache` backed by the stored sections for a restarted plain build, or null when none are held. */
	public function cache():Null<HlSectionCache> {
		var current = currentFormat();
		if (current == "")
			return null;
		var sections:Map<String, HlStoredSection> = [];
		for (path => unit in entriesFor(current)) {
			sections.set(path, {
				path: path,
				fingerprint: unit.fingerprint,
				bytes: unit.bytes,
				digestLow: unit.digestLow,
				digestHigh: unit.digestHigh,
				digest: Format.hex(unit.digestHigh, 8).toUpperCase() + Format.hex(unit.digestLow, 8).toUpperCase()
			});
		}
		return HlSectionCache.fromStored(current, sections);
	}

	/**
	 * Records the sections of a completed plain build's `cache` for persistence when the store is saved, in the time of the
	 * sections that changed when its module's sections are those of the last one. `check` (`--check-reuse`) records them all and
	 * compares.
	 */
	public function record(cache:HlSectionCache, check:Bool = false):Void {
		var current = currentFormat(),
			paths = cache.writtenPaths(),
			sections = cache.writtenSections(),
			last = recordedPaths;
		if (paths != null && paths == last && current == cache.writtenFormat() && current != ""
			&& sections.length == recordedSections.length && recordChanged(paths, sections)) {
			if (check)
				checkRecorded(cache);
			return;
		}
		recordedPaths = null;
		var exported = cache.exportStored();
		if (exported.format == "")
			return;
		var nextUnits:Map<String, StoredBackendUnit> = [];
		for (path => section in exported.sections)
			nextUnits.set(path,
				unitOf(path, section.fingerprint, section.digestLow, section.digestHigh, section.bytes));
		recordUnits(exported.format, nextUnits);
		if (paths != null) {
			var all = true;
			for (section in sections)
				if (section.fingerprint == null)
					all = false;
			if (all) {
				recordedPaths = paths;
				recordedSections = sections.copy();
			}
		}
	}

	/** Records the sections that are other objects than the recorded ones; false when one cannot be stored by itself. */
	function recordChanged(paths:Array<String>, sections:Array<HlSectionEntry>):Bool {
		for (id in 0...sections.length) {
			var section = sections[id];
			if (section == recordedSections[id])
				continue;
			var fingerprint = section.fingerprint;
			if (fingerprint == null)
				return false;
			recordUnit(unitOf(paths[id], fingerprint, section.digestLow, section.digestHigh, section.bytes));
			recordedSections[id] = section;
		}
		return true;
	}

	function checkRecorded(cache:HlSectionCache):Void {
		var exported = cache.exportStored(), held = entriesFor(exported.format), count = 0, expected = 0;
		for (_ in held.keys())
			count++;
		for (path => section in exported.sections) {
			expected++;
			var unit = held.get(path);
			if (unit == null || !StoredBackendUnits.sameFingerprint(unit.fingerprint, section.fingerprint)
				|| unit.digestLow != section.digestLow || unit.digestHigh != section.digestHigh)
				throw new InternalError('--check-reuse: the stored section of "$path" differs from the one written');
		}
		if (count != expected)
			throw new InternalError("--check-reuse: other sections are stored than were written");
	}

	static function unitOf(path:String, fingerprint:HlSectionFingerprint, digestLow:Int, digestHigh:Int,
			bytes:std.bytes.Bytes):StoredBackendUnit
		return {
			key: path,
			fingerprint: fingerprint,
			digestLow: digestLow,
			digestHigh: digestHigh,
			bytes: bytes
		};
}
