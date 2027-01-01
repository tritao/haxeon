package compiler.backend.hl;

/**
 * The source snapshots of the module `HlValidator` last checked: a build that keeps them (`HlSectionCache`) does not hash a
 * content object again under the hash it was checked against. A function's mark is its own (`HlFunction.validated`), as a
 * function never changes.
 */
class HlValidationMarks {
	/** The list checked, which is never changed in place; a compiled module's is in order of hash. */
	public var snapshots:Array<HlCode.HlSourceSnapshot> = [];

	public function new() {}
}
