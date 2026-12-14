package compiler.backend.hl.persistence;

import compiler.ir.codec.IrFunctionTable;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * Lazy-loaded query store kind for `HlSectionManifest` (direct subclass of `QueryKindBase`, with `IrFunctionTable` as its
 * required table so `sources` reload with exact `IrFunction` identities).
 */
@:nullSafety(Strict)
class StoredHlManifest extends QueryKindBase {
	public static inline final KIND = "hl-section-manifest";

	final table:IrFunctionTable;
	var manifest:Null<HlSectionManifest> = null;
	var dirty = false;
	var cleared = false;

	public function new(table:IrFunctionTable) {
		super(KIND);
		this.table = table;
		keyIdentity = QueryKeyIdentity.unnamed();
	}

	override function supportsLazyLoad():Bool
		return true;

	override function requiredTable():Null<QueryObjectTable>
		return table;

	/** The persisted manifest of the last plain build, loading lazily from the store if needed, or null when none is held. */
	public function current():Null<HlSectionManifest> {
		ensureLoaded();
		return manifest;
	}

	/** Records `next` as the manifest of the completed plain build. Passing the same instance leaves `dirty` unchanged. */
	public function record(next:Null<HlSectionManifest>):Void {
		ensureLoaded();
		if (next != null && next != manifest) {
			manifest = next;
			dirty = true;
			cleared = false;
		}
	}

	/**
	 * Clears any held or deferred manifest without decoding it, marking a delta tombstone so a saved store cannot serve a stale
	 * manifest alongside newer stored sections after a warm build that skipped manifest recomputation.
	 */
	public function invalidate():Void {
		var hadStored = manifest != null || pendingDatabase != null;
		cancelPendingLoad();
		if (hadStored) {
			manifest = null;
			dirty = true;
			cleared = true;
		}
	}

	override function changedSince(since:Int):Bool
		return (manifest != null && (since == 0 || dirty)) || (cleared && since != 0 && dirty);

	override function save(output:QueryStoreWriter, since:Int):Void {
		if (since != 0 && !dirty) {
			output.flag(false);
			return;
		}
		var current = manifest;
		if (current == null) {
			if (cleared && since != 0) {
				// Delta tombstone: empty format string tells `HlSectionManifest.read` to clear any earlier segment's manifest.
				output.flag(true);
				output.text("");
				dirty = false;
				cleared = false;
				return;
			}
			output.flag(false);
			dirty = false;
			cleared = false;
			return;
		}
		output.flag(true);
		HlSectionManifest.write(current, table, output);
		dirty = false;
		cleared = false;
	}

	override function loadKeys(input:QueryStoreReader):Void {
		loadedMemosAt = input.tell();
	}

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		if (!input.flag())
			return;
		manifest = HlSectionManifest.read(table, input);
		dirty = false;
		cleared = false;
	}
}
