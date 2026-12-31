package compiler.compilation;

import compiler.modules.ModuleState;

/**
 * How much of the program an analysis loads before it answers (`AnalysisRequest.bodyLoading`). What it leaves is what
 * `indexedBodyModules` does not name, so an analysis without them loads everything.
 */
enum BodyLoading {
	/** Every module is parsed whole, and every body the analysis selects is typed. */
	Full;

	/**
	 * Every module is parsed whole, but a session's first analysis types the declarations of the whole program and, of the
	 * function bodies, only those of `indexedBodyModules` (and the constructors and the entry point): an editor shows the open
	 * files before the rest is typed. The modules left (`ModuleState.deferredBodies`) are typed by the next full analysis. A
	 * program with a `@:noGc` function defers nothing, as its audit reads every body.
	 */
	DeferTyping;

	/**
	 * As `DeferTyping`, and the modules outside `indexedBodyModules`, the entry and the roots are parsed as headers, including by
	 * warm analyses.
	 */
	HeaderOnlyImports;

	/** Whether bodies may be left untyped for a later analysis. */
	public function defersTyping():Bool
		return this != Full;

	/** Whether modules may be left parsed as headers. */
	public function parsesHeaders():Bool
		return this == HeaderOnlyImports;

	/** Whether a kept program holds enough of `state` to answer an analysis that loads this much. */
	public function serves(state:ModuleState):Bool
		return (parsesHeaders() || !state.headerOnly) && (defersTyping() || state.deferredBodies == null);
}
