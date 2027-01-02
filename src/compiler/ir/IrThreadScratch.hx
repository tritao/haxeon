package compiler.ir;

import compiler.ir.IrSsaVariables.IrBuilderScratch;
import compiler.ir.analysis.IrExactValues;
import compiler.ir.analysis.IrScratchArena;
import compiler.ir.passes.IrLicm;
import compiler.ir.passes.arrays.IrBoundsCheckElimination;
import compiler.ir.passes.arrays.IrLoopBoundsVersioning;
import compiler.ir.passes.cleanup.IrGvn;
import compiler.ir.passes.cleanup.IrProvenTraps;
import compiler.ir.passes.cleanup.IrSccp;
import compiler.ir.passes.objects.IrDevirtualization;
import compiler.ir.passes.objects.IrStructureAccess;
import compiler.ir.passes.scalars.IrEscapeSroa;
import compiler.ir.passes.values.IrInlineValueLayout;

/**
 * Central release coordinator for all per-thread compiler IR scratch caches.
 *
 * Releases every thread-local scratch buffer, worker table, spare edit slab, packed-body decode cache,
 * verification scratch, and idle scratch arena owned by `compiler.ir.*` so one-shot compiles do not pin
 * dead IR scratch past the IR phase and persistent compile servers drop it between builds.
 *
 * Active scoped thread-locals — `IrEntryPrune.current` (pipeline check watch) and
 * `IrVerifyTable.threadReader` (parallel memoized verification reader) — are intentionally excluded here
 * because their lifecycles are bracketed by their respective scopes.
 */
class IrThreadScratch {
	/** Releases all per-thread IR scratch caches on the calling thread. */
	public static function release():Void {
		// Edit slabs and packed-body string/LZ4 decode scratch.
		IrBody.releaseEditScratch();
		IrPackedBody.releaseDecodeScratch();
		// Core IR building, pass, verification, and arena scratch.
		IrPassScratch.releaseThreadScratch();
		IrBodyBuilder.releaseThreadScratch();
		IrBuilderScratch.releaseThreadScratch();
		IrVerifier.releaseThreadScratch();
		IrScratchArena.releaseThreadScratch();
		// Per-thread IR analysis and optimization pass scratch.
		IrExactValues.releaseThreadScratch();
		IrDevirtualization.releaseThreadScratch();
		IrStructureAccess.releaseThreadScratch();
		IrInlineValueLayout.releaseThreadScratch();
		IrSccp.releaseThreadScratch();
		IrEscapeSroa.releaseThreadScratch();
		IrBoundsCheckElimination.releaseThreadScratch();
		IrLicm.releaseThreadScratch();
		IrGvn.releaseThreadScratch();
		IrLoopBoundsVersioning.releaseThreadScratch();
		IrProvenTraps.releaseThreadScratch();
	}
}
