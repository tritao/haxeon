package compiler.backend.hl;

import haxe.ds.ObjectMap;
import haxe.io.Bytes;

/**
 * The source snapshots `HlValidator` has checked, by object: a build that keeps them (`HlSectionCache`) does not check them again
 * while they are the same objects. A function's mark is its own (`HlFunction.validated`), as a function never changes.
 */
class HlValidationMarks {
	var snapshots:ObjectMap<Bytes, Int> = new ObjectMap();

	public function new() {}

	/** Keeps the marks of the snapshots of the module just validated only. */
	public function retainSnapshots(active:Array<Bytes>):Void {
		var kept = new ObjectMap<Bytes, Int>();
		for (content in active) {
			var sourceHash = snapshots.get(content);
			if (sourceHash != null)
				kept.set(content, sourceHash);
		}
		snapshots = kept;
	}

	public function isSnapshotValidated(content:Bytes, sourceHash:Int):Bool
		return snapshots.get(content) == sourceHash;

	public function markSnapshotValidated(content:Bytes, sourceHash:Int):Void
		snapshots.set(content, sourceHash);
}
