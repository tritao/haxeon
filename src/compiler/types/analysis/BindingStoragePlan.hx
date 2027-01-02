package compiler.types.analysis;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.CellStorageKind;
import compiler.types.TypedAst.TypedLocal;

private typedef StorageCandidate = {
	final cellPrefix:String;
	final kind:CellStorageKind;
	final exceptionEdge:Bool;
}

/** Resolves declaration-site storage requests, by declaration identity (`BindingWalker`), to the typed locals they bind. */
class BindingStoragePlan {
	// Each table is made with its first entry: most functions need no cell.
	var candidates:Null<Map<Int, StorageCandidate>> = null;

	/** The cells bound so far. */
	var bound:Null<BoundCells> = null;

	/** Declarations a closure can write, distinct from cells needed only for parent writes or exception edges. */
	var closureWrites:Null<Map<Int, Bool>> = null;

	/** How many `closureWrites` holds: most functions have none, and an impure call asks after every visible local. */
	var closureWriteCount = 0;

	/** Cells named so far under each prefix. */
	var prefixCounts:Null<Map<String, Int>> = null;

	public function new() {}

	public function addClosureWrite(declaration:Int):Void {
		var writes = closureWrites;
		if (writes == null)
			closureWrites = writes = [];
		if (!writes.exists(declaration)) {
			writes.set(declaration, true);
			closureWriteCount++;
		}
	}

	public function removeClosureWrite(declaration:Int):Void {
		var writes = closureWrites;
		if (writes != null && writes.remove(declaration))
			closureWriteCount--;
	}

	public function isClosureWrite(declaration:Int):Bool {
		var writes = closureWrites;
		return closureWriteCount > 0 && writes != null && writes.exists(declaration);
	}

	public function hasClosureWrites():Bool
		return closureWriteCount > 0;

	public function request(declaration:Int, cellPrefix:String, kind:CellStorageKind):Void {
		var requested = candidates;
		if (requested == null)
			candidates = requested = [];
		var current = requested.get(declaration);
		if (current == null)
			requested.set(declaration, {
				cellPrefix: cellPrefix,
				kind: kind,
				exceptionEdge: kind == ExceptionEdge
			});
		else if (current.kind == ExceptionEdge && kind == MutableCapture)
			requested.set(declaration, {
				cellPrefix: cellPrefix,
				kind: kind,
				exceptionEdge: true
			});
		else if (kind == ExceptionEdge && !current.exceptionEdge)
			requested.set(declaration, {
				cellPrefix: current.cellPrefix,
				kind: current.kind,
				exceptionEdge: true
			});
	}

	public function candidateKind(declaration:Int):Null<CellStorageKind> {
		var requested = candidates, candidate = requested == null ? null : requested.get(declaration);
		return candidate == null ? null : candidate.kind;
	}

	public function bind(declaration:Int, local:TypedLocal, type:CompilerType):Null<String> {
		var requested = candidates, candidate = requested == null ? null : requested.get(declaration);
		if (candidate == null)
			return null;
		var cells = boundCells();
		if (!cells.cells.exists(local)) {
			cells.cells.set(local, cellName(candidate.cellPrefix));
			cells.types.set(local, type);
			cells.kinds.set(local, candidate.kind);
			if (candidate.exceptionEdge)
				cells.exceptionEdges.set(local, true);
		}
		return cells.cells.get(local);
	}

	/**
	 * Drops `MutableCapture` cells that no remaining closure in the finished body actually captures (for example,
	 * when every lambda that referenced the local was inlined into a fused iterator loop). Cells also needed for
	 * exception edges are kept as `ExceptionEdge`.
	 */
	public function pruneUnusedMutableCaptures(usedCellClasses:Map<String, Bool>):Void {
		var cells = bound;
		if (cells == null)
			return;
		var toRemove:Array<TypedLocal> = [];
		for (local => cellClass in cells.cells) {
			if (cells.kinds.get(local) == MutableCapture && !usedCellClasses.exists(cellClass)) {
				if (cells.exceptionEdges.exists(local))
					cells.kinds.set(local, ExceptionEdge);
				else
					toRemove.push(local);
			}
		}
		for (local in toRemove) {
			cells.cells.remove(local);
			cells.types.remove(local);
			cells.kinds.remove(local);
		}
		var anyLeft = false;
		for (_ in cells.cells.keys()) {
			anyLeft = true;
			break;
		}
		if (!anyLeft)
			bound = null;
	}

	public function requestBinding(local:TypedLocal, cellPrefix:String, kind:CellStorageKind,
			type:CompilerType):String {
		var cells = boundCells();
		var name = cells.cells.get(local);
		if (name == null) {
			name = cellName(cellPrefix);
			cells.cells.set(local, name);
			cells.types.set(local, type);
			cells.kinds.set(local, kind);
		} else if (cells.kinds.get(local) == ExceptionEdge && kind == MutableCapture)
			cells.kinds.set(local, kind);
		return name;
	}

	function boundCells():BoundCells {
		var cells = bound;
		if (cells == null)
			bound = cells = new BoundCells();
		return cells;
	}

	/**
	 * A cell class is named by its prefix (`$cell:<function>:<local>`) and the order the function declares cells under it, not by
	 * the binding's spelling, which counts every local declared before it: a new local above a captured one would rename its cell, change
	 * the layout of every closure environment holding it, and turn a patchable edit into a reload.
	 */
	function cellName(prefix:String):String {
		var counts = prefixCounts;
		if (counts == null)
			prefixCounts = counts = [];
		var ordinal:Int = counts.get(prefix) ?? 0;
		counts.set(prefix, ordinal + 1);
		return prefix + "#" + ordinal;
	}

	/** The cell class `local` is stored in, or null. */
	public function cell(local:TypedLocal):Null<String> {
		var cells = bound;
		return cells == null ? null : cells.cells.get(local);
	}

	/** The storage kind of the cell `local` is kept in, or null when it has none. */
	public function cellKind(local:TypedLocal):Null<CellStorageKind> {
		var cells = bound;
		return cells == null ? null : cells.kinds.get(local);
	}

	/** Whether any local was bound to a cell. */
	public function hasCells():Bool
		return bound != null;

	/** The cell class of each local bound to one: a copy. */
	public function cellsCopy():Map<TypedLocal, String> {
		var cells = bound;
		return cells == null ? [] : cells.cells.copy();
	}

	/** Calls `each` with the class, value type and storage kind of each cell bound, in the order they were bound. */
	public function forEachCell(each:(cellClass:String, type:CompilerType, kind:CellStorageKind) -> Void):Void
		forEachBoundCell((_, cellClass, type, kind) -> each(cellClass, type, kind));

	/** Calls `each` with the local, class, value type and storage kind of each cell bound, in the order they were bound. */
	public function forEachBoundCell(each:(local:TypedLocal, cellClass:String, type:CompilerType,
		kind:CellStorageKind) -> Void):Void {
		var cells = bound;
		if (cells == null)
			return;
		for (local => cellClass in cells.cells) {
			var type = cells.types.get(local), kind = cells.kinds.get(local);
			if (type != null && kind != null)
				each(local, cellClass, type, kind);
		}
	}
}

/** The cells a `BindingStoragePlan` bound locals to, with each cell's value type and storage kind. */
private class BoundCells {
	public final cells:Map<TypedLocal, String> = [];
	public final types:Map<TypedLocal, CompilerType> = [];
	public final kinds:Map<TypedLocal, CellStorageKind> = [];
	public final exceptionEdges:Map<TypedLocal, Bool> = [];

	public function new() {}
}
