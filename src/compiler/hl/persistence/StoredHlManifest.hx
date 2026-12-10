package compiler.hl.persistence;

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
class StoredHlManifest extends QueryKindBase {
	public static inline final KIND = "hl-section-manifest";

	final table:IrFunctionTable;
	var manifest:Null<HlSectionManifest> = null;
	var dirty = false;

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
		}
	}

	override function changedSince(since:Int):Bool
		return manifest != null && (since == 0 || dirty);

	override function save(output:QueryStoreWriter, since:Int):Void {
		if (manifest == null || (since != 0 && !dirty)) {
			output.flag(false);
			return;
		}
		output.flag(true);
		HlSectionManifest.write(manifest, table, output);
		dirty = false;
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
	}
}
