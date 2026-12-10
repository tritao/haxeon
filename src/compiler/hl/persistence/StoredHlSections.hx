package compiler.hl.persistence;

import compiler.hl.HlSectionWriter.HlSectionCache;
import compiler.hl.HlSectionWriter.HlSectionFingerprint;
import compiler.hl.HlSectionWriter.HlStoredSection;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * The encoded HashLink module sections of the last plain build, as a query store keeps them across restarts (ADR 0025,
 * Slice C3). Each section is stored by its module path with a 128-bit process-independent fingerprint of everything its
 * encoding read (`HlSectionFingerprint`), its content digest, and its compressed section bytes. A restarted plain build
 * hands these to `HlSectionWriter.write`, reusing every section whose fingerprint matches without re-encoding or
 * re-compressing it. Incremental segments write only the sections added or changed since the previous save.
 */
class StoredHlSections extends QueryKindBase {
	public static inline final KIND = "hl-sections";

	/** The format (`HlSectionWriter.format`) of `sections`, or empty before any sections were loaded or recorded. */
	var format = "";

	/** Current sections by module path (loaded from the store and/or recorded by builds in this process). */
	var sections:Map<String, HlStoredSection> = [];

	/** Format and section snapshots as last saved to or loaded from the store, for incremental delta writes. */
	var savedFormat = "";

	var savedEntries:Map<String, HlStoredSection> = [];

	/** Whether `format` or any entry in `sections` differs from what was last saved to or loaded from the store. */
	var dirty = false;

	public function new() {
		super(KIND);
		keyIdentity = QueryKeyIdentity.unnamed();
	}

	/** An `HlSectionCache` backed by the stored sections for a restarted plain build, or null when none are held. */
	public function cache():Null<HlSectionCache> {
		if (format == "")
			return null;
		return HlSectionCache.fromStored(format, sections);
	}

	/** Records the sections of a completed plain build's `cache` for persistence when the store is saved. */
	public function record(cache:HlSectionCache):Void {
		var exported = cache.exportStored();
		if (exported.format == "")
			return;
		var nextFormat = exported.format, nextSections = exported.sections;
		if (nextFormat != format) {
			format = nextFormat;
			sections = nextSections;
			dirty = true;
			return;
		}
		var changed = false;
		for (path => entry in nextSections) {
			var previous = sections.get(path);
			if (previous == null || !sameStored(previous, entry)) {
				changed = true;
				break;
			}
		}
		if (!changed) {
			var nextCount = 0, currentCount = 0;
			for (_ in nextSections.keys())
				nextCount++;
			for (_ in sections.keys())
				currentCount++;
			if (nextCount != currentCount)
				changed = true;
		}
		if (changed) {
			sections = nextSections;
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
		var toWrite:Array<HlStoredSection> = [];
		for (path => section in sections) {
			if (full) {
				toWrite.push(section);
			} else {
				var saved = savedEntries.get(path);
				if (saved == null || !sameStored(saved, section))
					toWrite.push(section);
			}
		}
		toWrite.sort((a, b) -> Reflect.compare(a.path, b.path));
		output.count(toWrite.length);
		for (section in toWrite) {
			var fp = section.fingerprint;
			output.text(section.path);
			output.scalar(fp.first);
			output.scalar(fp.second);
			output.scalar(fp.third);
			output.scalar(fp.fourth);
			output.scalar(section.digestLow);
			output.scalar(section.digestHigh);
			output.bytes(section.bytes);
		}
		if (full) {
			savedFormat = format;
			savedEntries = [for (path => section in sections) path => section];
		} else {
			for (section in toWrite)
				savedEntries.set(section.path, section);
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
			sections = [];
			savedEntries = [];
		}
		for (_ in 0...count) {
			var path = input.text(),
				fp:HlSectionFingerprint = {
					first: input.scalar(),
					second: input.scalar(),
					third: input.scalar(),
					fourth: input.scalar()
				},
				digestLow = input.scalar(),
				digestHigh = input.scalar(),
				digest = StringTools.hex(digestHigh, 8) + StringTools.hex(digestLow, 8),
				bytes = input.bytesInPlace();
			var entry:HlStoredSection = {
				path: path,
				fingerprint: fp,
				bytes: bytes,
				digestLow: digestLow,
				digestHigh: digestHigh,
				digest: digest
			};
			sections.set(path, entry);
			savedEntries.set(path, entry);
		}
		savedFormat = format;
		dirty = false;
	}

	static inline function sameStored(left:HlStoredSection, right:HlStoredSection):Bool
		return left.digestLow == right.digestLow && left.digestHigh == right.digestHigh
			&& left.fingerprint.first == right.fingerprint.first
			&& left.fingerprint.second == right.fingerprint.second
			&& left.fingerprint.third == right.fingerprint.third
			&& left.fingerprint.fourth == right.fingerprint.fourth;
}
