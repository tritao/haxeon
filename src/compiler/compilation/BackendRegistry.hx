package compiler.compilation;

import compiler.backend.BackendTarget;
import compiler.ir.Ir.IrClassIdState;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.QueryDatabase;
import runtime.ValueText;
import std.bytes.Bytes;

/** Opaque backend-owned ABI baseline carried across session publications (e.g. HashLink's `RuntimeAbiDescriptor`). */
interface BackendAbiBaseline {}

/** Opaque backend-owned per-build state carried into `BackendSession.reuse` (e.g. HashLink's `HlModuleAssembler`). */
interface BackendBuildState {}

/**
 * Backend-owned query kinds and caches attached to `SessionScope`. Registered after the frontend and IR kinds so full-compiler
 * query databases preserve their exact kind numbering while analysis-only and Wasm-only builds register only what they need.
 */
interface BackendSessionCaches {
	/** Registers any additional warm caches that belong after `IrStageMemos.registerWarmCaches()`. */
	function registerWarmCaches():Void;
	function clearWarmCaches():Void;
	function clear():Void;
	/** Drops backend-owned per-unit cache entries for a removed function key. */
	function forgetUnit(key:Int):Void;
}

/** Initial session state decoded by a `BackendRegistry` for a new or resumed compiler. */
typedef DecodedBackendSession = {
	final moduleId:Bytes;
	final backend:BackendSession;
	final publishedAbi:Null<BackendAbiBaseline>;
	final classIds:Null<IrClassIdState>;
	final publicationTracking:Bool;
	final acknowledgedRevision:Int;
	final acknowledgedAbi:Null<BackendAbiBaseline>;
	final backendAvailable:Bool;
	final compiledOnce:Bool;
	final livePatching:Bool;
	final rehydrationBaseline:Null<Map<String, Bytes>>;
	final typeState:Null<Bytes>;
	final specializationState:Null<Bytes>;
}

/**
 * Supplies the concrete codegen backend(s) and backend-owned session state for a `CompilerBase`.
 *
 * Inverting this dependency lets:
 * - the full compiler (`Compiler` / `AllBackendsRegistry`) provide `hl`, `hlc`, `wasm32`, and `wasm-gc`,
 * - the desktop LSP (`LspMain` / `LanguageService`) run analysis-only with zero codegen backends, and
 * - the web playground (`WebLspMain`) provide `wasm32` only without preprocessor guards.
 */
interface BackendRegistry {
	/** Creates the initial module ID and backend session (fresh when `identityState` is null). */
	function createSession(target:BackendTarget, ?identityState:Bytes):DecodedBackendSession;

	/** Returns a backend session for `target`, reusing `current` when the registry has no codegen for it. */
	function sessionForTarget(target:BackendTarget, current:BackendSession):BackendSession;

	/** Whether this registry can compile code for `target`. */
	function supportsTarget(target:BackendTarget):Bool;

	/** Registers backend-specific query kinds on `queries` (called before `IrStageMemos.registerWarmCaches()`). */
	function createSessionCaches(queries:QueryDatabase, stageMemos:IrStageMemos,
			functions:IrFunctionTable):Null<BackendSessionCaches>;

	/** Encodes persistent backend identity/layout state, or empty bytes when the registry has none. */
	function exportIdentityState(compiler:compiler.CompilerBase):Bytes;
}

/** No-op backend session used by analysis-only compilers (e.g. desktop and web LSP). */
class AnalysisOnlyBackendSession implements BackendSession {
	var target:BackendTarget;

	public function new(?target:BackendTarget) {
		this.target = target == null ? HashLink : target;
	}

	public function backendTarget():BackendTarget
		return target;

	public function forCandidate():BackendSession
		return new AnalysisOnlyBackendSession(target);

	public function readsEveryFunction():Bool
		return true;

	public function environmentKey(context:CompilationContext):String
		return "analysis-only:" + ValueText.of(target);

	public function assemble(context:CompilationContext, ir:compiler.ir.Ir.IrProgram, regenerated:Array<String>,
			token:Null<compiler.core.CancellationToken>):BackendSession.BackendAssemblyResult
		throw new compiler.core.InternalError("An analysis-only backend session cannot emit code");

	public function reuse(previous:BackendSession.BackendAssemblyResult,
			at:Float):BackendSession.BackendAssemblyResult
		throw new compiler.core.InternalError("An analysis-only backend session cannot reuse codegen artifacts");

	public function difference(previous:BackendSession.BackendAssemblyResult,
			fresh:BackendSession.BackendAssemblyResult):Null<String>
		return null;

	public function clearSnapshotCache():Void {}

	public function withoutPatch(artifact:BackendArtifact):BackendArtifact
		return artifact;

	public function patchSize(result:BackendSession.BackendAssemblyResult):Int
		return 0;

	public function supportsRetraction():Bool
		return false;

	public function liveRevision():Int
		return 0;

	public function continueAfterRetraction(latest:Int):BackendSession
		return this;

	public function compacting():BackendSession
		throw new compiler.core.InternalError("Compacting a module is a HashLink operation");

	public function liveInitializers(generator:compiler.ir.gen.IrGenerator,
			typed:compiler.types.TypedAst.TypedProgram):Array<compiler.ir.IrFunction>
		return [];

	public function retainedBytes():Int return 0;

	public function packLowered(scratch:compiler.core.Lz4Scratch):Void {}

	public function wasm():Null<WasmBackendSession> return null;

	public function captureLivePositions(context:CompilationContext, cached:Array<compiler.ir.IrFunction>,
			ir:compiler.ir.Ir.IrProgram):Void {}
}

/** Backend registry with zero codegen backends, for analysis-only language service hosts. */
class AnalysisOnlyBackendRegistry implements BackendRegistry {
	public static final instance:BackendRegistry = new AnalysisOnlyBackendRegistry();

	function new() {}

	public function createSession(target:BackendTarget, ?identityState:Bytes):DecodedBackendSession {
		if (identityState != null && identityState.length > 0)
			throw new compiler.core.InternalError("Live identity state is not supported in an analysis-only session");
		return {
			moduleId: Bytes.alloc(16),
			backend: new AnalysisOnlyBackendSession(target),
			publishedAbi: null,
			classIds: null,
			publicationTracking: false,
			acknowledgedRevision: 0,
			acknowledgedAbi: null,
			backendAvailable: false,
			compiledOnce: false,
			livePatching: false,
			rehydrationBaseline: null,
			typeState: null,
			specializationState: null
		};
	}

	public function sessionForTarget(target:BackendTarget, current:BackendSession):BackendSession
		return new AnalysisOnlyBackendSession(target);

	public function supportsTarget(target:BackendTarget):Bool
		return false;

	public function createSessionCaches(queries:QueryDatabase, stageMemos:IrStageMemos,
			functions:IrFunctionTable):Null<BackendSessionCaches>
		return null;

	public function exportIdentityState(compiler:compiler.CompilerBase):Bytes
		return Bytes.alloc(0);
}
