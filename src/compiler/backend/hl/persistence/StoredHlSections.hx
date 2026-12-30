package compiler.backend.hl.persistence;

import compiler.backend.hl.HlSectionWriter.HlSectionCache;
import compiler.backend.hl.HlSectionWriter.HlStoredSection;
import compiler.query.StoredBackendUnits;
import std.text.Format;

/**
 * The encoded HashLink module sections of the last plain build, as a query store keeps them across restarts (ADR 0025,
 * Slice C3). Thin adapter over `StoredBackendUnits` keyed by module path with a 128-bit `HlSectionFingerprint`, content
 * digest, and compressed section bytes.
 */
class StoredHlSections extends StoredBackendUnits {
	public static inline final KIND = "hl-sections";

	public function new() {
		super(KIND, false);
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

	/** Records the sections of a completed plain build's `cache` for persistence when the store is saved. */
	public function record(cache:HlSectionCache):Void {
		var exported = cache.exportStored();
		if (exported.format == "")
			return;
		var nextUnits:Map<String, StoredBackendUnit> = [];
		for (path => section in exported.sections) {
			nextUnits.set(path, {
				key: path,
				fingerprint: section.fingerprint,
				digestLow: section.digestLow,
				digestHigh: section.digestHigh,
				bytes: section.bytes
			});
		}
		recordUnits(exported.format, nextUnits);
	}
}
