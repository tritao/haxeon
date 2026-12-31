package compiler.compilation;

import compiler.backend.BackendTarget;
import compiler.core.CancellationToken;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.gen.IrGenerator;
import compiler.types.TypedAst.TypedProgram;

/** What the session's backend holds in one retained store, for `SessionMemoryReport`. */
typedef BackendRetainedStore = {
	final name:String;
	final entries:Int;
	final estimatedBytes:Int;

	/** The functions the store holds code for, or 0 for a store that does not count them. */
	final functions:Int;
}

/**
 * Opaque backend-owned result of assembling one build's IR, which `PipelineSnapshot` keeps for a build whose inputs are equal
 * (`AssembledBackend`).
 */
interface BackendProduct {}

/**
 * The backend of a compilation session, as far as analysis sees it: its target and the state it keeps from one build to the
 * next. The compiler owns one (`CompilerBase.backend`). A build works on the candidate's copy (`forCandidate`) and the compiler
 * adopts it with the rest of the candidate, so a failed or rejected build leaves the session's backend as it was. A backend that
 * emits code is a `CodegenBackendSession`, which only a compiler that builds names.
 */
interface BackendSession {
	/** The target this session builds for. */
	function backendTarget():BackendTarget;

	/** The session a candidate build works on. */
	function forCandidate():BackendSession;

	/**
	 * Whether assembly reads every function of the program in each build. A backend that keeps what it made of each function reads
	 * the functions a build changed alone, so the session holds the others packed between builds (`IrStageMemos.ended`).
	 */
	function readsEveryFunction():Bool;

	/** Assembles `ir` and drops the result, failing where the backend does: the `@:noGc` audit of a Wasm target (`NoGcCheck`). */
	function auditByAssembling(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			token:Null<CancellationToken>):Void;

	/** Drops any transient source-snapshot cache retained on an acknowledged publication baseline. */
	function clearSnapshotCache():Void;

	/** Whether this backend holds a live revision history that can be retracted. */
	function supportsRetraction():Bool;

	/** The latest live revision number published by this backend before retracting. */
	function liveRevision():Int;

	/** Returns a session whose revision counter continues past `latest` after retracting to an older snapshot. */
	function continueAfterRetraction(latest:Int):BackendSession;

	/** Generates live field initializers for newly added fields on published objects (HashLink live builds only). */
	function liveInitializers(generator:IrGenerator, typed:TypedProgram):Array<IrFunction>;

	/** Captures positional source placements and texts for live lambda alignment (HashLink live builds only). */
	function captureLivePositions(context:CompilationContext, cached:Array<IrFunction>, ir:IrProgram):Void;

	/** Packs lowered function bodies held by this session between builds (no-op for backends without packed bodies). */
	function packLowered(scratch:compiler.core.Lz4Scratch):Void;

	/** The stores this backend retains between builds, empty for one that keeps none. */
	function retainedStores():Array<BackendRetainedStore>;
}
