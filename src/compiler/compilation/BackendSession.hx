package compiler.compilation;

import compiler.abi.PatchPlanner.AbiChange;
import compiler.backend.BackendTarget;
import compiler.compilation.BackendRegistry.BackendAbiBaseline;
import compiler.compilation.BackendRegistry.BackendBuildState;
import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.core.CancellationToken;
import compiler.ir.Ir.IrProgram;
import compiler.ir.IrFunction;
import compiler.ir.gen.IrGenerator;
import compiler.types.TypedAst.TypedProgram;

/** What a backend made of one build's IR. */
typedef BackendAssemblyResult = {
	final artifact:BackendArtifact;

	/** Opaque backend-owned build state (e.g. HashLink's assembler); a reused result gives it back to the session. */
	final backendState:Null<BackendBuildState>;

	/**
	 * Opaque backend-owned runtime ABI baseline the next build plans against; null for backends that do not live-patch or
	 * plain builds that keep no session.
	 */
	final abi:Null<BackendAbiBaseline>;

	final reloadReasons:Array<AbiChange>;

	/** The function slots a patch replaces. */
	final changedFunctions:Array<String>;

	final requiresReload:Bool;

	/** The artifact is the one the running module already has. */
	final unchanged:Bool;

	final baseRevision:Int;
	final revision:Int;
	final moduleFunctions:Int;
	final moduleNatives:Int;

	/** Functions taken from the last plain build's lowering, and how many of them were re-indexed (see `HlFunctionQueries.lowered`). */
	final linkedFunctions:Int;

	final movedFunctions:Int;

	/**
	 * For a module written as sections: how many of them the build encoded, of how many, and how many came out changed
	 * (`HlSectionWriter`).
	 */
	@:optional final sectionsEncoded:Null<String>;

	final timings:BackendTimings;
	final abiPlanningDoneAt:Float;
	final backendAssemblyDoneAt:Float;
	final patchEncodingDoneAt:Float;
	final assemblerCopyMs:Float;
	final snapshotAttachmentMs:Float;
	final allocationPhases:Array<PhaseAllocation>;
}

/** Where a backend's assembly spent its time (ms), for `CompileMetrics`. */
typedef BackendTimings = {
	final cachePreparationMs:Float;
	final loweringMs:Float;
	final publicationMs:Float;
	final verificationMs:Float;
	final metadataMs:Float;
	final functionLoweringMs:Float;
	final debugAssemblyMs:Float;
	final lowerFinalizationMs:Float;
}

/**
 * The backend of a compilation session: what turns a build's final IR into the target's artifact, and the state it keeps from
 * one build to the next. The compiler owns one (`CompilerBase.backend`). A build works on the candidate's copy (`forCandidate`)
 * and the compiler adopts it with the rest of the candidate, so a failed or rejected build leaves the session's backend as it was.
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

	/** What assembly reads besides the IR: equal keys and an equal IR give the same artifact (see `PipelineSnapshot`). */
	function environmentKey(context:CompilationContext):String;

	function assemble(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			token:Null<CancellationToken>):BackendAssemblyResult;

	/** An earlier result for this build: the artifact and the state it left stay, the timings are this build's (none). */
	function reuse(previous:BackendAssemblyResult, at:Float):BackendAssemblyResult;

	/** Why an artifact made from the same inputs differs from `previous`, or null when it is the same artifact. */
	function difference(previous:BackendAssemblyResult, fresh:BackendAssemblyResult):Null<String>;

	/** Drops any transient source-snapshot cache retained on an acknowledged publication baseline. */
	function clearSnapshotCache():Void;

	/** Returns a cached artifact with any single-use patch payload removed. */
	function withoutPatch(artifact:BackendArtifact):BackendArtifact;

	/** Byte length of the patch payload carried by `result`, or 0 for non-patching backends. */
	function patchSize(result:BackendAssemblyResult):Int;

	/** Whether this backend holds a live revision history that can be retracted. */
	function supportsRetraction():Bool;

	/** The latest live revision number published by this backend before retracting. */
	function liveRevision():Int;

	/** Returns a session whose revision counter continues past `latest` after retracting to an older snapshot. */
	function continueAfterRetraction(latest:Int):BackendSession;

	/** Returns a session configured to lay out a fresh module (`CompilerBase.compact`). */
	function compacting():BackendSession;

	/** Generates live field initializers for newly added fields on published objects (HashLink live builds only). */
	function liveInitializers(generator:IrGenerator, typed:TypedProgram):Array<IrFunction>;

	/** Captures positional source placements and texts for live lambda alignment (HashLink live builds only). */
	function captureLivePositions(context:CompilationContext, cached:Array<IrFunction>, ir:IrProgram):Void;

	/** Packs lowered function bodies held by this session between builds (no-op for backends without packed bodies). */
	function packLowered(scratch:compiler.core.Lz4Scratch):Void;

	/** Estimated retained bytes of the last build's module and live patch state, or null for a backend that is not Wasm's. */
	function wasmRetainedBytes():Null<Int>;
}
