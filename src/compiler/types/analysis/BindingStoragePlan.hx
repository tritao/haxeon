package compiler.types.analysis;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.CellStorageKind;
import compiler.types.TypedAst.TypedLocal;

private typedef StorageCandidate = {
	final cellPrefix:String;
	final kind:CellStorageKind;
}

/** Resolves declaration-site storage requests to the typed locals they bind. */
class BindingStoragePlan {
	final candidates:Map<String, StorageCandidate> = [];

	public final cells:Map<TypedLocal, String> = [];
	public final types:Map<TypedLocal, CompilerType> = [];
	public final kinds:Map<TypedLocal, CellStorageKind> = [];

	/** Declarations a closure can write, distinct from cells needed only for parent writes or exception edges. */
	final closureWrites:Map<String, Bool> = [];

	/** How many `closureWrites` holds: most functions have none, and an impure call asks after every visible local. */
	var closureWriteCount = 0;

	/** Cells named so far under each prefix. */
	final prefixCounts:Map<String, Int> = [];

	public function new() {}

	public function addClosureWrite(declaration:String):Void
		if (!closureWrites.exists(declaration)) {
			closureWrites.set(declaration, true);
			closureWriteCount++;
		}

	public function removeClosureWrite(declaration:String):Void
		if (closureWrites.remove(declaration))
			closureWriteCount--;

	public function isClosureWrite(declaration:String):Bool
		return closureWriteCount > 0 && closureWrites.exists(declaration);

	public function hasClosureWrites():Bool
		return closureWriteCount > 0;

	public function request(declarationKey:String, cellPrefix:String, kind:CellStorageKind):Void {
		var current = candidates.get(declarationKey);
		if (current == null || current.kind == ExceptionEdge && kind == MutableCapture)
			candidates.set(declarationKey, {cellPrefix: cellPrefix, kind: kind});
	}

	public function hasCandidate(declarationKey:String):Bool
		return candidates.exists(declarationKey);

	public function candidateKind(declarationKey:String):Null<CellStorageKind> {
		var candidate = candidates.get(declarationKey);
		return candidate == null ? null : candidate.kind;
	}

	public function candidateSourceNames():Array<String> {
		var result:Map<String, Bool> = [];
		for (declarationKey in candidates.keys()) {
			var separator = declarationKey.lastIndexOf("@");
			result.set(separator < 0 ? declarationKey : declarationKey.substring(0, separator), true);
		}
		return [for (name in result.keys()) name];
	}

	public function bind(declarationKey:String, local:TypedLocal, type:CompilerType):Null<String> {
		var candidate = candidates.get(declarationKey);
		if (candidate == null)
			return null;
		if (!cells.exists(local)) {
			cells.set(local, cellName(candidate.cellPrefix));
			types.set(local, type);
			kinds.set(local, candidate.kind);
		}
		return cells.get(local);
	}

	public function requestBinding(local:TypedLocal, cellPrefix:String, kind:CellStorageKind,
			type:CompilerType):String {
		if (!cells.exists(local)) {
			cells.set(local, cellName(cellPrefix));
			types.set(local, type);
			kinds.set(local, kind);
		} else if (kinds.get(local) == ExceptionEdge && kind == MutableCapture)
			kinds.set(local, kind);
		return cells.get(local);
	}

	/**
	 * A cell class is named by its prefix (`$cell:<function>:<local>`) and the order the function declares cells under it, not by
	 * the binding's spelling, which counts every local declared before it: a new local above a captured one would rename its cell, change
	 * the layout of every closure environment holding it, and turn a patchable edit into a reload.
	 */
	function cellName(prefix:String):String {
		var ordinal:Int = prefixCounts.exists(prefix) ? prefixCounts.get(prefix) : 0;
		prefixCounts.set(prefix, ordinal + 1);
		return prefix + "#" + ordinal;
	}

	public function cell(local:TypedLocal):Null<String>
		return cells.get(local);
}
