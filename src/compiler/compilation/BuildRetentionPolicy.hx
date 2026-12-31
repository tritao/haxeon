package compiler.compilation;

/**
 * Immutable retention and memory-release policy computed once per build from the build's mode flags
 * and, for a diagnostics-only check, the readers known once the module graph is complete (`forFrontend`).
 *
 * Centralizes every phase-boundary release decision so frontend and pipeline stages do not duplicate
 * ad-hoc boolean combinations of session, live-patching, reuse-checking and store flags. What it releases is build data: the
 * state every build reads (`SessionState`), which a session also keeps for its next build, let go as soon as the phases that read
 * it are over when nothing will build on it again, so the peak stays low. The memos only a next build reads are in the session
 * scope (`SessionScope`), which a build without a session never writes, so none of them has a release here.
 */
final class BuildRetentionPolicy {
	/**
	 * Release raw tokens, ASTs, semantic models and lookup parses right after semantic assembly canonicalizes
	 * the program (`SessionState.releaseParses`, `ModuleAnalyzer.releaseLookupParses`).
	 *
	 * Typing reads the canonical program alone and import suggestions re-parse on demand. A session, an
	 * index or an analysis with downstream readers keeps the parses.
	 */
	public final releaseParsesAfterAssembly:Bool;

	/**
	 * Release syntax function bodies (and parses) once typing finishes
	 * (`SemanticAssembly.releaseBodies`, `SessionState.releaseBodies`).
	 *
	 * Holds on diagnostics-only checks and sessionless lowering builds: publication reads the typed
	 * program alone, so syntax bodies are dead once typing ends and releasing them early lets the GC reclaim
	 * syntax pages before publication. One-shot `--query-store` builds (`keepSession && releaseSyntaxAfterTyping`)
	 * keep bodies until `releaseSyntaxAfterTables` so `TypingWarnings.publish` and incremental publication / store
	 * persistence can still inspect them.
	 */
	public final releaseBodiesAfterTyping:Bool;

	/**
	 * Release declaration-level expressions (`defaultValue`, `initializer`, metadata arguments) alongside bodies
	 * once typing finishes (`SemanticAssembly.releaseExpressions`, `SessionState.releaseExpressions`, typed
	 * metadata expressions).
	 *
	 * Holds when `releaseBodiesAfterTyping && !livePatching && !checkReuse`: on plain non-session builds nothing
	 * reads declaration expressions after typing, letting the `syntax` lifetime group empty out before
	 * publication. Kept under `--live` (`livePatching`) because live patching still reads parameter default
	 * expressions from `semanticProgram.signatures` during IR pipeline setup (`ir.parameterDefaults`), and kept
	 * under `--check-reuse` (`checkReuse`) so reuse verification can re-inspect declaration expressions and keys.
	 */
	public final releaseExpressionsAfterTyping:Bool;

	/**
	 * Release module tokens, ASTs, semantic models, lookup parses and canonical declarations once typing and
	 * publication finish and before IR table assembly (`SessionState.releaseSyntax`,
	 * `ModuleAnalyzer.releaseLookupParses`).
	 *
	 * Holds on lowering builds that either keep no session or explicitly drop syntax after typing
	 * (`lowerToIr && (!keepSession || releaseSyntaxAfterTyping)`). In particular, one-shot `--query-store` builds
	 * (`CompilerDriver.compileOnce`, where `keepSession` is true so typed products and IR memos persist to the
	 * store) release syntax here—after `TypingWarnings.publish` and publication, rather than before—because the
	 * query store persists typed products, outlines and IR memos rather than raw syntax trees or canonical
	 * declarations.
	 */
	public final releaseSyntaxAfterTables:Bool;

	/**
	 * Release the `SemanticAssemblyResult`'s canonical program and declarations alongside
	 * `releaseSyntaxAfterTables` (`SemanticAssembly.releaseSyntax`).
	 *
	 * Holds when `releaseSyntaxAfterTables && !checkReuse`: `--check-reuse` keeps assembly syntax so it can run
	 * fresh prune verification (`freshPrune`) against the assembly's canonical functions.
	 */
	public final releaseAssemblySyntaxAfterTables:Bool;

	/**
	 * Release the typed program, `TypedDeclarations`, incremental invalidation records, per-module typed units
	 * and frontend publication scratch once IR tables are assembled (and `SessionState.releaseRetained` before
	 * the backend).
	 *
	 * Holds on lowering builds that keep no session (`lowerToIr && !keepSession`): downstream IR pipeline and
	 * backend phases read the IR tables and final IR alone. (Under `--live`, `semanticProgram`, outlines and
	 * source texts still stay until the IR pipeline finishes reading parameter defaults and positional sources.)
	 */
	public final releaseTypedAfterTables:Bool;

	/**
	 * Release pre-pipeline generated IR (`build.cached`, `state.releaseGeneratedIr`) before
	 * `IrProgramAssembler.assemble` runs its 30 assembly stages, so two full copies of the IR are never live at
	 * once.
	 *
	 * Holds when `lowerToIr && !keepSession && !livePatching && !describesRuntimeAbi`: on a one-shot plain
	 * HashLink build, nothing reads the pre-pipeline functions after `assemble` receives them. Kept when
	 * `keepSession` is on (later builds reuse generated IR), when `livePatching` is on (positional places/sources
	 * scan `cached` after `assemble`), or when `describesRuntimeAbi` is on (positional fingerprints scan `cached`
	 * after `assemble`, e.g. Wasm or live builds).
	 */
	public final releaseGeneratedIrBeforePipeline:Bool;

	/**
	 * Clear the frontend's pre-assembly IR table arrays (`objects`, `initializers`, `canonicalObjects`,
	 * `interfaces`, `enums`, `staticFields`, `irNatives`, `irCNatives`) right after `IrProgramAssembler.assemble`
	 * returns.
	 *
	 * Holds when `lowerToIr && !keepSession && !livePatching`: once `assemble` produces the `IrProgram`, those
	 * arrays are dead on non-session, non-live builds. Kept when `keepSession` or `livePatching` is on.
	 */
	public final releasePipelineTablesAfterAssemble:Bool;

	/**
	 * Release any remaining pre-pipeline generated IR (`build.cached`, `state.releaseGeneratedIr`) before
	 * `IrPipeline.target.run` executes target passes, leaving the pipeline holding the only copy of the program.
	 *
	 * Holds on lowering builds that keep no session (`lowerToIr && !keepSession`): by this point positional
	 * fingerprints (`describesRuntimeAbi`) and positional places/sources (`livePatching`) have already been
	 * extracted from `cached`, so only a kept session will read the generator's functions again.
	 */
	public final releaseCachedBeforeTargetPasses:Bool;

	/** A diagnostics-only check needs neither function bodies nor per-module publication after typing. */
	public final discardTypedBodies:Bool;

	/**
	 * AnalysisTransaction permits restored headers only for a fresh fast check with no body, declaration,
	 * recovery or index readers. A possible NoGcCheck audit needs the entire program for fallback lowering.
	 */
	public static function forFrontend(context:CompilationContext, lowerToIr:Bool, indexSemantics:Bool,
			names:Array<String>):BuildRetentionPolicy {
		if (lowerToIr || context.lowers || context.session != null || !context.allowRestoredHeaders
			|| indexSemantics || context.readsBodies || context.tolerateUnresolved
			|| mayAuditNoGc(context, names))
			return context.retentionPolicy(lowerToIr, indexSemantics);
		return of(context, lowerToIr, indexSemantics, diagnosticsOnly: true);
	}

	/**
	 * The policy of a pass over `context` that does or does not lower and index. The rest of what decides it is the context's, as
	 * it is now: whether it still keeps a session (`CompilationContext.endSession`), patches live, checks reuse and describes a
	 * runtime ABI.
	 */
	public static function of(context:CompilationContext, lowerToIr:Bool, indexSemantics:Bool,
			diagnosticsOnly:Bool = false):BuildRetentionPolicy
		return new BuildRetentionPolicy(context.session != null, context.releaseSyntaxAfterTyping, context.livePatching,
			context.options.checkReuse, indexSemantics, lowerToIr, context.describesRuntimeAbi(), diagnosticsOnly);

	/** Same source filter as NoGcCheck.declared, before the typed functions are available. */
	public static function mayAuditNoGc(context:CompilationContext, names:Array<String>):Bool {
		for (name in names) {
			var module = context.state.modules.get(name);
			if (module != null && !module.source.isStandardLibrarySource && module.source.text.contains("@:noGc"))
				return true;
		}
		return false;
	}

	public function new(keepSession:Bool, releaseSyntaxAfterTyping:Bool, livePatching:Bool, checkReuse:Bool,
			indexSemantics:Bool, lowerToIr:Bool, describesRuntimeAbi:Bool, diagnosticsOnly:Bool = false) {
		discardTypedBodies = diagnosticsOnly && !lowerToIr && !keepSession && !indexSemantics && !livePatching
			&& !checkReuse;
		releaseBodiesAfterTyping = (lowerToIr && !keepSession) || discardTypedBodies;
		releaseParsesAfterAssembly = releaseBodiesAfterTyping && !indexSemantics;
		releaseExpressionsAfterTyping = releaseBodiesAfterTyping && !livePatching && !checkReuse;
		releaseSyntaxAfterTables = lowerToIr && (!keepSession || releaseSyntaxAfterTyping);
		releaseAssemblySyntaxAfterTables = releaseSyntaxAfterTables && !checkReuse;
		releaseTypedAfterTables = lowerToIr && !keepSession;
		releaseGeneratedIrBeforePipeline = lowerToIr && !keepSession && !livePatching && !describesRuntimeAbi;
		releasePipelineTablesAfterAssemble = lowerToIr && !keepSession && !livePatching;
		releaseCachedBeforeTargetPasses = lowerToIr && !keepSession;
	}

	public static function compute(keepSession:Bool, releaseSyntaxAfterTyping:Bool, livePatching:Bool, checkReuse:Bool,
			indexSemantics:Bool, lowerToIr:Bool, describesRuntimeAbi:Bool):BuildRetentionPolicy
		return new BuildRetentionPolicy(keepSession, releaseSyntaxAfterTyping, livePatching, checkReuse, indexSemantics,
			lowerToIr, describesRuntimeAbi);
}
