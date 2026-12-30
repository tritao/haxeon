package compiler;

import compiler.compilation.AllBackendsRegistry;
import compiler.core.InternalError;
import compiler.ffi.FfiRegistry.FfiConfiguration;
import std.bytes.Bytes;

/** Public alias for a host-native declaration accepted by the compiler. */
typedef NativeFunction = compiler.CompilerBase.BaseNativeFunction;

/** Artifacts, invalidation details, and publication metadata from a successful build. */
typedef CompileResult = compiler.CompilerBase.BaseCompileResult;

/** Work and output-size counters measured for one compilation. */
typedef CompileMetrics = compiler.CompilerBase.BaseCompileMetrics;

/** Non-mutating validation outcome for a prospective source update. */
typedef ValidationResult = compiler.CompilerBase.BaseValidationResult;

/** Semantic analysis completed without runtime artifact assembly or publication. */
typedef AnalysisResult = compiler.CompilerBase.BaseAnalysisResult;

/** What an analysis (`Compiler.analyze`) is for. A field left out takes the default an editor's analysis has. */
typedef AnalysisRequest = compiler.CompilerBase.BaseAnalysisRequest;

/**
 * Full persistent incremental compiler with all codegen backends (`hl`, `hlc`, `wasm32`, `wasm-gc`).
 *
 * Analysis-only and single-backend hosts (e.g. `LspMain`, `WebLspMain`) construct `CompilerBase` directly with
 * `AnalysisOnlyBackendRegistry` or `Wasm32OnlyBackendRegistry` so unused backends are pruned naturally by reachability.
 */
class Compiler extends CompilerBase {
	public function new(stdlib:String, ?identityState:Bytes, ?ffiConfiguration:FfiConfiguration,
			?stored:compiler.query.QueryStore.StoredQueries) {
		super(stdlib, AllBackendsRegistry.instance, identityState, ffiConfiguration, stored);
	}

	/**
	 * Starts this compiler, before its first build, from `session`'s class ids. A session keeps each class's id as classes come
	 * and go, where a new one numbers them by name, so a fresh build equals a warm one only from the same ids: a check that
	 * compares them starts the fresh build so.
	 *
	 * Declared here alone: an override in this class that only narrowed the result would put a bridge in the compiler's own
	 * method tables, and `IrOverrideBridges` makes every function again in a program with one, in each warm or restarted build.
	 */
	public function withClassIdsOf(session:CompilerBase):Compiler {
		if (state.compiledOnce)
			throw new InternalError("Class ids are given to a compiler before its first build");
		state.classIds = session.state.classIds;
		return this;
	}

	/** `diagnostic`, a warning of module `module` its source does not suppress, at the level `rules` give it, or null when it is off. */
	public static function warningAtLevel(rules:Array<compiler.WarningRule>, module:String,
			diagnostic:compiler.core.Diagnostic):Null<compiler.core.Diagnostic>
		return CompilerBase.warningAtLevel(rules, module, diagnostic);

	/**
	 * Reports, as `reportWarnings` does, the warnings a stored build result gave (`BuildResults.answer`), at the levels `rules`
	 * give them: a build the store answers has no compiler.
	 */
	public static function reportStoredWarnings(rules:Array<compiler.WarningRule>,
			stored:Array<{module:String, diagnostic:compiler.core.Diagnostic}>,
			report:(Array<compiler.core.Diagnostic>) -> Void, warningsAsErrors:Bool = false):Void
		CompilerBase.reportStoredWarnings(rules, stored, report, warningsAsErrors);
}
