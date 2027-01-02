package compiler.compilation;

import compiler.core.FileVersion;
import compiler.core.SegmentedOutput;
import compiler.semantic.ModuleCanonicalizer;
import compiler.syntax.Lexer;
import compiler.types.analysis.PurityInference;
import compiler.types.analysis.ScopePool;
import compiler.types.analysis.ScopeScratch;

/**
 * Per-thread scratch release coordinator for the frontend and core compiler layers (`core`, `syntax`, `semantic`, `types`).
 *
 * Kept backend-free so frontend-only and single-backend hosts (`editor.lsp.LspMain`, `editor.lsp.WebLspMain`) never pull
 * in `compiler.backend.hl.*` or `compiler.driver.*`. Called by `FrontendCompilation` on one-shot builds and by
 * `compiler.driver.CompilerThreadScratch.releaseAll()` between compile-server builds.
 */
class FrontendThreadScratch {
	/** Releases all per-thread frontend and core scratch caches on the calling thread. */
	public static function release():Void {
		FileVersion.releaseThreadScratch();
		SegmentedOutput.releaseThreadScratch();
		Lexer.releaseScratch();
		ModuleCanonicalizer.releaseThreadScratch();
		PurityInference.releaseThreadScratch();
		ScopeScratch.release();
		ScopePool.release();
	}
}
