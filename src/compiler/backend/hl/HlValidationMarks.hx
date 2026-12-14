package compiler.backend.hl;

import haxe.io.Bytes;

/**
 * The source snapshots `HlValidator` has checked, by source hash with the content checked against it: a build that keeps them
 * (`HlSectionCache`) does not hash them again while each hash holds the same content object. Keyed by the hash, not by the
 * content: HashLink bytes are no object, so an identity table over them hashes a new box per lookup and never finds a key. A
 * function's mark is its own (`HlFunction.validated`), as a function never changes.
 */
@:nullSafety(Strict)
class HlValidationMarks {
	var snapshots:Map<Int, Bytes> = [];

	public function new() {}

	/** Whether `content` is the content `sourceHash` was last checked against: the same object, compared by reference. */
	public function isSnapshotValidated(content:Bytes, sourceHash:Int):Bool {
		var checked = snapshots.get(sourceHash);
		return checked != null && checked == content;
	}

	/** Keeps the marks of the snapshots of the module just validated, `validated` by hash, only. */
	public function retainSnapshots(validated:Map<Int, Bytes>):Void
		snapshots = validated;
}
