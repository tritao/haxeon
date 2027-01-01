package compiler.backend.hl.incremental;

import compiler.ir.Ir.IrProgram;
import compiler.ir.analysis.IrReachability;
import compiler.ir.analysis.IrReachability.IrTableUsesScratch;

/**
 * A plain HashLink build, which no running module addresses by slot or stable id: it writes only what the entry reaches, from a
 * fresh assembler. `HashLinkBackendSession` and `CBackendSession` assemble plain builds from programs already pruned in
 * `IrPipeline`, trimming only their declaration tables (`trim`) with no duplicate reachability walk; standalone `HlBackend`
 * callers that hand in an unpruned `IrProgram` still prune from the entry first.
 */
class HlPlainBuild {
	/**
	 * What a plain module is made of: a copy of `program` with its declaration tables (`natives`, `staticFields`, `objects`)
	 * trimmed to what the kept functions reference. When `queries` is given, reads per-function table uses through the persisted
	 * `plainTableUses` summary so settled restarts decode no stored bodies (`IrReachability.trimTablesFromSummary`); otherwise scans
	 * the kept functions directly (`IrReachability.trimTablesFromProgram`). When `program` was not pruned by `IrPipeline`
	 * (`program.reachedNatives == null`, e.g. standalone `HlBackend` tests), prunes from `program.entryPoint` first.
	 * `program` itself keeps everything (other backends and tools read it). With `queries`, the result carries them
	 * (`HlSessionProgram`).
	 */
	public static function trim(program:IrProgram, checkReuse:Bool = false, ?queries:HlFunctionQueries,
			?run:compiler.ir.pipeline.IrFunctionPass.IrStageRun):IrProgram {
		var trimmed = program.copy();
		if (program.reachedNatives != null) {
			if (queries != null) {
				var scratch = new IrTableUsesScratch();
				var revision = queries.plainTableUses.refresh(queries.database, trimmed.functions,
					fn -> IrReachability.tableUsesWithScratch(fn, scratch), item -> item, checkReuse,
					"plain table uses", run);
				trimToUses(trimmed, revision, checkReuse, queries);
			} else {
				IrReachability.trimTablesFromProgram(trimmed);
			}
		} else {
			var walk = IrReachability.walkWithGeneratedRuntimeRoots(program, program.entryPoint, null, true);
			IrReachability.prune(trimmed, walk.reachable);
			IrReachability.trimTables(trimmed, walk);
		}
		if (checkReuse)
			IrReachability.checkTables(trimmed);
		return queries == null ? trimmed : new HlSessionProgram(trimmed, queries);
	}

	/**
	 * Trims `program`'s tables to what its functions use (`plainTableUses`, whose set `revision` tells), taking those of the
	 * session's last build when the trim would read the same. The uses are copied out of the summary only when the set is not the
	 * last trim's, or to check (`checkReuse`).
	 */
	static function trimToUses(program:IrProgram, revision:Int, checkReuse:Bool, queries:HlFunctionQueries):Void {
		var summary = queries.plainTableUses, last = queries.trimmedTables, uses:Null<Array<String>> = null;
		if (last != null && revision != 0 && revision == last.usesRevision && !checkReuse) {
			if (last.readsSame(program)) {
				summary.readSet(queries.database);
				last.applyTo(program);
				return;
			}
		}
		var named = summary.named(queries.database, checkReuse);
		var held = last != null && last.holdsFor(program, named) ? last : null;
		if (held != null && !checkReuse) {
			held.usesRevision = revision;
			held.applyTo(program);
			return;
		}
		var tables = new HlTrimmedTables(program, named, revision);
		IrReachability.trimTablesFromSummary(program, named);
		if (held != null)
			held.verify(program);
		tables.made(program);
		queries.trimmedTables = tables;
	}

	/** Assembles `program` as a plain build with no session: trimmed to the reached program, a fresh assembler that keeps nothing. */
	public static function assemble(program:IrProgram, developmentMetadata:Bool,
			?sources:compiler.core.SourceAnchor.SourceAnchors):HlModuleAssembler.HlAssemblyResult {
		var plain = trim(program), assembler = assembler(developmentMetadata);
		assembler.sources = sources;
		return assembler.assemble(plain, [for (fn in plain.functions) fn.name], Patch);
	}

	/** The fresh assembler of a plain build, which keeps nothing for a next one. */
	public static function assembler(developmentMetadata:Bool):HlModuleAssembler {
		var assembler = new HlModuleAssembler();
		assembler.fieldReserve = 0;
		assembler.developmentMetadata = developmentMetadata;
		assembler.irVerified = true;
		assembler.livePatching = false;
		return assembler;
	}
}
