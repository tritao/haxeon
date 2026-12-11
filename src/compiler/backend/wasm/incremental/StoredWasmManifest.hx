package compiler.backend.wasm.incremental;

import compiler.ir.codec.IrFunctionTable;
import compiler.query.QueryKind.QueryKindBase;
import compiler.query.QueryStore.QueryKeyIdentity;
import compiler.query.QueryStore.QueryObjectTable;
import compiler.query.QueryStore.QueryStoreLoad;
import compiler.query.QueryStore.QueryStoreReader;
import compiler.query.QueryStore.QueryStoreWriter;

/**
 * Lazy-loaded query store kind for `WasmBuildManifest` (`wasm-manifest`), with `IrFunctionTable` as its required table so
 * `sources` reload with exact `IrFunction` identities. Non-Wasm builds never deserialize this kind.
 */
@:nullSafety(Strict)
class StoredWasmManifest extends QueryKindBase {
	public static inline final KIND = "wasm-manifest";

	final table:IrFunctionTable;
	var manifest:Null<WasmBuildManifest> = null;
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

	/** Whether a deferred load from a query store is still pending (never accessed yet). */
	public function isPendingLoad():Bool
		return pendingDatabase != null;

	/** The persisted manifest of the last Wasm build, loading lazily from the store if needed, or null when none is held. */
	public function current():Null<WasmBuildManifest> {
		ensureLoaded();
		return manifest;
	}

	/** Records `next` as the manifest of the completed Wasm build. Passing the same instance leaves `dirty` unchanged. */
	public function record(next:Null<WasmBuildManifest>):Void {
		ensureLoaded();
		if (next != null && next != manifest) {
			manifest = next;
			dirty = true;
		}
	}

	override function changedSince(since:Int):Bool
		return manifest != null && (since == 0 || dirty);

	override function save(output:QueryStoreWriter, since:Int):Void {
		var current = manifest;
		if (current == null || (since != 0 && !dirty)) {
			output.flag(false);
			return;
		}
		output.flag(true);
		WasmBuildManifest.write(current, table, output);
		dirty = false;
	}

	override function loadKeys(input:QueryStoreReader):Void {
		loadedMemosAt = input.tell();
	}

	override function loadMemos(input:QueryStoreReader, load:QueryStoreLoad):Void {
		input.seek(loadedMemosAt);
		if (!input.flag())
			return;
		manifest = WasmBuildManifest.read(table, input);
		dirty = false;
	}
}
