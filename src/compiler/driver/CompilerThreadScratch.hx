package compiler.driver;

import compiler.backend.hl.HlFunction;
import compiler.compilation.FrontendThreadScratch;
import compiler.ir.IrThreadScratch;

/**
 * Central release coordinator for all per-thread compiler scratch caches across the entire compiler.
 *
 * Delegates frontend/core scratch release to `FrontendThreadScratch.release()`, IR-layer scratch release to
 * `IrThreadScratch.release()`, and backend scratch release to `HlFunction.releaseThreadScratch()`. Lives in
 * `compiler.driver` so frontend-only and single-backend hosts (`LspMain`, `WebLspMain`) do not pull in the
 * HashLink backend (`tests/tooling/BackendBoundary.hx`).
 *
 * Active scoped thread-locals — `SourceFileTable.transients`, `IrEntryPrune.current`, and
 * `IrVerifyTable.threadReader` — are annotated `@:threadScoped` and intentionally excluded because their
 * lifecycles are bracketed by their respective scopes. `Lexer.operatorTables` is a tiny bounded immutable
 * lookup table (~60 1-3 byte operator strings) and is also intentionally retained.
 *
 * `CompilerStaticsMain` verifies programmatically (via `lint.ThreadLocalScratchAudit`) that every
 * `ThreadLocal` in `src/compiler/` is either released through `CompilerThreadScratch` / `FrontendThreadScratch` /
 * `IrThreadScratch`, annotated `@:threadScoped("reason")`, or listed in `BOUNDED_IMMUTABLE_TABLES` with
 * `@:processWide("reason")`.
 */
class CompilerThreadScratch {
	/**
	 * Non-scratch `ThreadLocal` fields in `src/compiler/` that hold tiny, bounded, immutable lookup tables
	 * (not per-build scratch) and are intentionally retained across builds. Verified by `CompilerStaticsMain`
	 * to match an actual `@:processWide("reason")` declaration.
	 */
	public static final BOUNDED_IMMUTABLE_TABLES:std.collections.ReadonlyArray<String> = [
		"compiler.syntax.Lexer.operatorTables"
	];

	/** Releases all per-thread frontend/core scratch caches on the calling thread. */
	public static function releaseFrontend():Void
		FrontendThreadScratch.release();

	/** Releases all per-thread IR scratch caches on the calling thread. */
	public static function releaseIr():Void
		IrThreadScratch.release();

	/** Releases all per-thread backend scratch caches on the calling thread. */
	public static function releaseBackend():Void
		HlFunction.releaseThreadScratch();

	/** Releases every per-thread scratch cache across frontend, IR, and backend on the calling thread. */
	public static function releaseAll():Void {
		releaseFrontend();
		releaseIr();
		releaseBackend();
	}
}
