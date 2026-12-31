package compiler.compilation;

import compiler.abi.PatchPlanner.AbiChange;
import compiler.compilation.BackendRegistry.BackendAbiBaseline;
import compiler.compilation.BackendRegistry.BackendBuildState;
import compiler.compilation.BackendSession.BackendProduct;
import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;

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

/** A `BackendAssemblyResult` behind the `BackendProduct` marker analysis holds it as. */
class AssembledBackend implements BackendProduct {
	public final result:BackendAssemblyResult;

	public function new(result:BackendAssemblyResult)
		this.result = result;

	public static function unwrap(product:Null<BackendProduct>):Null<BackendAssemblyResult> {
		var wrapped:Null<AssembledBackend> = product == null ? null : product is AssembledBackend ? cast product : null;
		return wrapped == null ? null : wrapped.result;
	}
}

/** A `BackendSession` that turns a build's final IR into the target's artifact. */
interface CodegenBackendSession extends BackendSession {
	/** What assembly reads besides the IR: equal keys and an equal IR give the same artifact (see `PipelineSnapshot`). */
	function environmentKey(context:CompilationContext):String;

	/**
	 * `ir` as this target wants to read it, for `assemble`: `ir` itself where there is nothing to lower. It never edits `ir` or
	 * its functions, which the build's result and `PipelineSnapshot` keep and another target may read.
	 */
	function lowerIr(context:CompilationContext, ir:IrProgram):IrProgram;

	function assemble(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			token:Null<CancellationToken>):BackendAssemblyResult;

	/** An earlier result for this build: the artifact and the state it left stay, the timings are this build's (none). */
	function reuse(previous:BackendAssemblyResult, at:Float):BackendAssemblyResult;

	/** Why an artifact made from the same inputs differs from `previous`, or null when it is the same artifact. */
	function difference(previous:BackendAssemblyResult, fresh:BackendAssemblyResult):Null<String>;

	/** Returns a session configured to lay out a fresh module (`CodegenCompiler.compact`). */
	function compacting():BackendSession;
}

/** Reads a session's backend as one that emits code. */
class CodegenBackendSessions {
	/** `session` as a `CodegenBackendSession`; a registry that has no backend for the target gives one that cannot emit. */
	public static function of(session:BackendSession):CodegenBackendSession {
		var codegen:Null<CodegenBackendSession> = session is CodegenBackendSession ? cast session : null;
		if (codegen == null)
			throw new InternalError("An analysis-only backend session cannot emit code");
		return codegen;
	}
}
