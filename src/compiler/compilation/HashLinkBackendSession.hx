package compiler.compilation;

import compiler.compilation.AllBackendsRegistry.AllBackendSessionCaches;
import compiler.compilation.AllBackendsRegistry.HlAbiBaseline;
import compiler.compilation.AllBackendsRegistry.HlBuildState;

import compiler.core.PeakProbe;
import compiler.core.AllocationMeter;
import compiler.abi.LambdaAlignment;
import compiler.abi.PatchPlanner;
import compiler.abi.PatchPlanner.AbiChange;
import compiler.abi.PatchPlanner.PatchDecision;
import compiler.abi.RuntimeAbi;
import compiler.core.InternalError;
import compiler.backend.hl.incremental.HlModuleAssembler;
import compiler.backend.hl.incremental.HlRelocations.HlLoweredTables;
import compiler.backend.hl.incremental.HlFunctionQueries;
import compiler.backend.hl.incremental.HlPlainBuild;
import compiler.ir.Ir.IrProgram;
import compiler.core.CancellationToken;
import std.bytes.Bytes;
import compiler.backend.hl.HlCode;
import compiler.backend.hl.HlWriter;
import compiler.backend.BackendTarget;
import compiler.compilation.BackendArtifact;
import compiler.compilation.BackendSession.BackendAssemblyResult;
import compiler.compilation.BackendSession.BackendTimings;
import compiler.backend.hl.persistence.HlRuntimeIdentity;
import std.time.Clock;
import runtime.ValueText;

/**
 * The HashLink backend of a compilation session. It owns what the next HashLink build starts from: the assembler of the last
 * successful build (its layout and revision history, which live patches address), and the tables and sections of the last plain
 * build, which the next extends and keeps those it writes alike from; what lowering made of each function is in the session's
 * database (`HlFunctionQueries.lowered`). A build assembles on the candidate's copy (`forCandidate`), so a failed build leaves
 * them as they were.
 */
class HashLinkBackendSession implements BackendSession {
	/** The assembler of the last successful build. */
	public var assembler:HlModuleAssembler;

	/** The tables the last plain build relocated its functions into (`HlLoweredTables`). */
	public var loweredTables:Null<HlLoweredTables> = null;

	/** The module sections the last plain build wrote (`HlSectionWriter`). */
	public var sections:Null<compiler.backend.hl.HlSectionWriter.HlSectionCache> = null;

	/** The files the last module's debug locations are placed in (`HlCode.sources`): the module stays right while their texts do. */
	var placedFiles:Map<String, Bool> = [];

	/** Where this session's builds last placed each anchor, for the code a live module keeps of what an edit removed. */
	var placedAnchors = new compiler.core.SourceAnchor.SourceAnchorHistory();

	/** The last build's sources (`HlCode.sources`), whose placements the next build takes for the files whose text is the same. */
	var placedSources:Null<compiler.core.SourceAnchor.SourceAnchors> = null;

	/** Incremental reference counts of `HlFunction.anchors()` across non-manifest warm builds. */
	var snapshotCache:Null<HlSnapshotAnchorCache> = null;

	/** Under `--check-reuse`, the build id of each module this session wrote, by its bytes' SHA-256, and the reverse. */
	var buildIdsByContent:Map<String, String> = [];

	var contentsByBuildId:Map<String, String> = [];

	public function new(assembler:HlModuleAssembler)
		this.assembler = assembler;

	public function backendTarget():BackendTarget
		return HashLink;

	public function wasm():Null<WasmBackendSession>
		return null;

	/** Drops rebuildable caches on an archived retractable snapshot; retracted builds recompute them on demand. */
	public function clearSnapshotCache():Void {
		snapshotCache = null;
		sections = null;
		loweredTables = null;
		placedSources = null;
		assembler.clearArchivedCaches();
	}

	/**
	 * Holds packed the functions the last plain build lowered (`HlFunction.pack`): the session keeps them all, and the builds
	 * that follow read only those of a changed section again. Called with `SessionState.packBodies`, off the edit's path,
	 * where the session's host has a moment for it (`SessionScope.packedBetweenBuilds`).
	 */
	public function packLowered(scratch:compiler.core.Lz4Scratch):Void {
		var tables = loweredTables;
		if (tables != null)
			for (lowered in tables.lowered)
				if (lowered.fn.bodyDecoded())
					lowered.fn.pack(scratch);
	}

	/** Moves the packed functions, with the requests they made, out of the heap (`ColdArena`): called by a waiting server. */
	public function keepLoweredCold():Void {
		var tables = loweredTables;
		if (tables != null)
			for (lowered in tables.lowered) {
				lowered.fn.keepCold();
				lowered.requests.keepCold();
			}
	}

	/** Lowering keeps what it made of each function (`HlFunctionQueries`), and lowers again the ones a build changed. */
	public function readsEveryFunction():Bool
		return false;

	/** The same assembler and last plain build, which the candidate build replaces in its own copy. */
	public function forCandidate():BackendSession
		return over(assembler);

	/** This session's last plain build and placed files over `assembler`. */
	public function over(assembler:HlModuleAssembler):HashLinkBackendSession {
		var result = new HashLinkBackendSession(assembler);
		result.loweredTables = loweredTables;
		result.sections = sections;
		result.placedFiles = placedFiles;
		result.placedAnchors = placedAnchors;
		result.placedSources = placedSources;
		result.snapshotCache = snapshotCache;
		result.buildIdsByContent = buildIdsByContent;
		result.contentsByBuildId = contentsByBuildId;
		return result;
	}

	/** A session that assembles a fresh layout (`Compiler.compact`). */
	public function compacting():BackendSession {
		var result = new HashLinkBackendSession(new HlModuleAssembler());
		result.loweredTables = loweredTables;
		result.sections = sections;
		return result;
	}

	/** What the assembly reads besides the IR: an assembly made in an equal environment from an equal IR is the same module. */
	public function environmentKey(context:CompilationContext):String
		return [
			"live:" + context.livePatching,
			"development:" + context.developmentMetadata,
			"options:" + context.options.key(),
			"fieldReserve:" + context.liveFieldReserve,
			"lifetimes:" + compiler.semantic.LifetimeGroups.key(context.state.lifetimeGroups),
			// The module places its debug locations in the sources (`HlCode.sources`), which the IR leaves out.
			"sources:" + context.sourcesKey(placedFiles)
		].join(",");

	/** An earlier result for this build: the module and everything derived from it stay, the timings are this build's (none). */
	public function reuse(previous:BackendAssemblyResult, at:Float):BackendAssemblyResult {
		var reusedAssembler = HlBuildState.unwrap(previous.backendState);
		if (reusedAssembler == null)
			throw new InternalError("A HashLink session cannot reuse another backend's result");
		assembler = reusedAssembler;
		return {
			artifact: previous.artifact,
			backendState: new HlBuildState(reusedAssembler),
			abi: previous.abi,
			reloadReasons: previous.reloadReasons,
			changedFunctions: previous.changedFunctions,
			requiresReload: previous.requiresReload,
			unchanged: previous.unchanged,
			baseRevision: previous.baseRevision,
			revision: previous.revision,
			moduleFunctions: previous.moduleFunctions,
			moduleNatives: previous.moduleNatives,
			linkedFunctions: 0,
			movedFunctions: 0,
			timings: noTimings,
			abiPlanningDoneAt: at,
			backendAssemblyDoneAt: at,
			patchEncodingDoneAt: at,
			assemblerCopyMs: 0.0,
			snapshotAttachmentMs: 0.0,
			allocationPhases: []
		};
	}

	/** Why a module assembled from the same inputs differs from `previous`, or null when it is the same module. */
	public function difference(previous:BackendAssemblyResult, fresh:BackendAssemblyResult):Null<String>
		return BackendArtifacts.hashLink(previous.artifact).sections.sameBytes(BackendArtifacts.hashLink(fresh.artifact)
			.sections) ? null : "module sections differ";

	/**
	 * `indices` as `linked` numbers them, without the functions it drops: `kept`, the last build's, when it has exactly those
	 * entries, else a new map. Nothing changes either once made.
	 */
	static function linkedIndices(indices:Map<String, Int>, linked:Array<Int>,
			kept:Null<Map<String, Int>>):Map<String, Int> {
		if (kept != null) {
			var count = 0, same = true;
			for (name => index in indices) {
				var at = index < linked.length ? linked[index] : -1;
				if (at < 0)
					continue;
				count++;
				if (kept.get(name) != at) {
					same = false;
					break;
				}
			}
			if (same) {
				for (_ in kept.keys())
					count--;
				if (count == 0)
					return kept;
			}
		}
		var made:Map<String, Int> = [];
		for (name => index in indices) {
			var at = index < linked.length ? linked[index] : -1;
			if (at >= 0)
				made.set(name, at);
		}
		return made;
	}

	static final noTimings:BackendTimings = {
		cachePreparationMs: 0.0,
		loweringMs: 0.0,
		publicationMs: 0.0,
		verificationMs: 0.0,
		metadataMs: 0.0,
		functionLoweringMs: 0.0,
		debugAssemblyMs: 0.0,
		lowerFinalizationMs: 0.0
	};

	/** Assembles `ir`; the session keeps the candidate assembler, which the compiler adopts with the candidate. */
	public function assemble(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			token:Null<CancellationToken>):BackendAssemblyResult {
		var allocationAtStart = AllocationMeter.sample();
		PeakProbe.mark("backend-start");
		compiler.ir.analysis.IrReachability.IrReachabilityReport.report("final program", ir);
		// A compile that keeps no session builds once: nothing it would keep of each function is read again.
		var session = context.session,
			hlCaches = AllBackendSessionCaches.of(session),
			queries = hlCaches == null ? null : hlCaches.hlFunctions;
		var previousAbi = HlAbiBaseline.unwrap(context.state.publishedAbi),
			nextAbi = context.describesRuntimeAbi() ? RuntimeAbi.describe(ir,
				queries == null ? null : queries.abi, previousAbi) : null,
			baseAssembler = assembler;
		var assemblyIr = ir,
			programChange:Null<compiler.ir.pipeline.IrFunctionStages.ProgramChange> = (session != null
				&& session.stageMemos.finalChangesProgram == ir) ? session.stageMemos.finalChanges : null;
		if (!context.livePatching) {
			// A plain HashLink build writes only what is reachable from the entry: a function nothing reaches is not lowered or
			// encoded, and a class no reachable function mentions loses its methods. The program in the result keeps everything
			// (other backends and tools read it). A live module was pruned with the same walk and keeps every class, global and
			// declared method, so a reachability change moves nothing in its layout (docs/design/LIVE_PRUNING.md).
			var plain = preparePlain(context, ir, regenerated, queries, programChange);
			assemblyIr = plain.program;
			regenerated = plain.regenerated;
			programChange = plain.change;
		}
		// Lambdas are named by their position among their siblings. When an edit moved those names onto other functions, give
		// the running module's lambdas the names their functions have now (see `LambdaAlignment`), so the plan compares, and
		// the patch replaces, each function with itself. Only an assembler that holds the running layout can rename it.
		if (context.livePatching && baseAssembler.isPublished() && previousAbi != null && nextAbi != null) {
			var alignment = LambdaAlignment.align(previousAbi.positional, nextAbi.positional,
				ValueText.of(baseAssembler.lastRevision() + 1),
				LambdaAlignment.placesOf(previousAbi, nextAbi));
			if (alignment.steps.length > 0) {
				baseAssembler = baseAssembler.copy();
				baseAssembler.renameLambdas(alignment.steps);
				previousAbi = LambdaAlignment.renameAbi(previousAbi, alignment.steps);
			}
		}
		// Patch planning describes what a running module must do to adopt this build. Without live patching there is no
		// running module, and the plan would only mix session history into the build.
		var decision = context.livePatching && nextAbi != null ? PatchPlanner.plan(previousAbi, nextAbi, true,
			baseAssembler.isPublished(), ir.prunedFunctions) : PatchDecision.Patch,
			reloadReasons:Array<AbiChange> = switch decision {
				case Patch: [];
				case ReloadDomain(reasons): reasons;
				case Reject(diagnostics): throw new InternalError(diagnostics.join("; "));
			};
		reloadReasons.sort((a, b) -> std.Comparison.compare(ValueText.of(a), ValueText.of(b)));
		if (reloadReasons.length > 0)
			decision = ReloadDomain(reloadReasons);
		var abiPlanningDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterAbi = AllocationMeter.sample();
		// Without live patching nothing addresses this module by slot, symbol index or stable id, so assemble
		// from scratch: the result depends only on the source, never on what the session compiled before.
		// A plain build keeps the functions of the last ones whose IR is unchanged instead of lowering them again
		// (`HlFunctionQueries.lowered`), and extends the last one's tables.
		var plainBuild = !context.livePatching;
		var modules = [for (name => state in context.state.modules) name => state.source.contentHash()],
			declarations = context.state.declarationOwners,
			lifetimeGroupOf = (name:String) -> compiler.semantic.LifetimeGroups.groupOf(context.state.lifetimeGroups,
				name);
		var candidateAssembler = plainBuild ? new HlModuleAssembler() : (context.state.compiledOnce
			&& PatchPlanner.requiresFreshLayout(decision)) ? freshLayout(baseAssembler) : baseAssembler.copy();
		var previousSections = context.livePatching ? candidateAssembler.liveSections() : queries == null
			? null : (sections != null ? sections : queries.storedSections.cache());
		candidateAssembler.fieldReserve = context.livePatching ? context.liveFieldReserve : 0;
		candidateAssembler.developmentMetadata = context.developmentMetadata || context.livePatching;
		var sources = context.sourceAnchors(placedAnchors, placedSources);
		candidateAssembler.sources = sources;
		placedSources = sources;
		candidateAssembler.checkReuse = context.options.checkReuse;
		candidateAssembler.irVerified = true;
		candidateAssembler.consumesProgram = plainBuild && !context.keepsIr();
		candidateAssembler.livePatching = context.livePatching;
		candidateAssembler.queries = queries;
		if (plainBuild && queries != null) {
			candidateAssembler.loweredTables = loweredTables;
			// Manifest digests and full-program section metadata are only consumed on cold/restarted builds (`loweredTables == null`).
			// Warm builds reuse `loweredTables` and `HlSectionLayout` directly, so skip manifest work and invalidate any held manifest.
			if (loweredTables == null && !context.options.irCensus)
				candidateAssembler.manifestInputs = {
					manifest: queries.storedManifest.current(),
					previousSections: previousSections,
					modules: modules,
					declarations: declarations,
					lifetimeGroupOf: lifetimeGroupOf,
					compression: std.compression.Lz4Block.FAST
				};
		}
		var assemblerCopiedAt = Clock.unixTime() * 1000.0;
		var allocationAfterCopy = AllocationMeter.sample();
		// Only a live build keeps slots for the functions prototypes dispatch to; a plain one lays out a fresh module.
		var movesSlot:Null<(name:String) -> Bool> = null;
		if (nextAbi != null) {
			var abi:compiler.abi.RuntimeAbi.RuntimeAbiDescriptor = nextAbi;
			movesSlot = name -> PatchPlanner.movesOnSignatureChange(name, previousAbi, abi);
		}
		var assembly = candidateAssembler.assemble(assemblyIr, regenerated, decision,
			context.livePatching ? movesSlot : null, context.state.rehydrationBaseline,
			session == null || plainBuild ? null : session.stageMemos.verifyAnswers.preparedProgram(),
			plainBuild ? programChange : null);
		for (detail in assembly.layoutReasons)
			reloadReasons.push(AssemblyLayoutChanged(detail));
		for (reason in assembly.objectReasons)
			reloadReasons.push(reason);
		// The program goes before the collection below, so the rest of the backend runs without it. Only a build the fallback below
		// may assemble again still needs it.
		var manifestPlan = assembly.manifestPlan;
		var releases = plainBuild && !context.options.checkReuse,
			mayAssembleAgain = manifestPlan != null && manifestPlan.dirtyCount > 0;
		if (releases && !mayAssembleAgain)
			releaseAssembled(context, candidateAssembler, [assemblyIr, ir]);
		var assembledAt = Clock.unixTime() * 1000.0;
		PeakProbe.mark("backend-assembled");
		context.endPhase("backend");
		var allocationAfterAssembly = AllocationMeter.sample();
		snapshotCache = attachSourceTexts(context, assembly.module, candidateAssembler.developmentMetadata,
			manifestPlan, snapshotCache);
		if (manifestPlan != null && manifestPlan.dirtyCount > 0
			&& cleanSectionTextsChanged(assembly.module, manifestPlan, modules, declarations)) {
			// Ultra-rare: a dirty section began or ceased to name a source text whose declarations a clean section places.
			// Fall back to a full assembly so that clean section is encoded again.
			var fallback = new HlModuleAssembler();
			fallback.fieldReserve = candidateAssembler.fieldReserve;
			fallback.developmentMetadata = candidateAssembler.developmentMetadata;
			fallback.sources = candidateAssembler.sources;
			fallback.checkReuse = candidateAssembler.checkReuse;
			fallback.irVerified = candidateAssembler.irVerified;
			fallback.livePatching = false;
			fallback.queries = queries;
			assembly = fallback.assemble(assemblyIr, regenerated, decision, null,
				context.state.rehydrationBaseline);
			candidateAssembler = fallback;
			manifestPlan = null;
			snapshotCache = attachSourceTexts(context, assembly.module, candidateAssembler.developmentMetadata, null,
				snapshotCache);
		}
		if (releases && mayAssembleAgain)
			releaseAssembled(context, candidateAssembler, [assemblyIr, ir]);
		if (manifestPlan == null || manifestPlan.dirtyCount > 0)
			assembly.module.assignLifetimes(lifetimeGroupOf);
		notePlacedFiles(assembly.module, manifestPlan);
		// A build with functions kept from the last one must write the sections lowering every function gives: they are compared
		// once written, since the dense tables are numbered as each build asked for their entries.
		var freshModule:Null<HlCode> = null;
		if (plainBuild && candidateAssembler.reusedFunctions > 0 && context.options.checkReuse) {
			var fresh = new HlModuleAssembler();
			fresh.fieldReserve = candidateAssembler.fieldReserve;
			fresh.developmentMetadata = candidateAssembler.developmentMetadata;
			// Placed afresh, so the comparison covers the placements the candidate took from the last build too.
			fresh.sources = context.sourceAnchors(placedAnchors);
			fresh.irVerified = candidateAssembler.irVerified;
			var freshAssembly = fresh.assemble(assemblyIr, regenerated, decision, movesSlot,
				context.state.rehydrationBaseline);
			attachSourceTexts(context, freshAssembly.module, fresh.developmentMetadata);
			freshAssembly.module
				.assignLifetimes(name -> compiler.semantic.LifetimeGroups.groupOf(context.state.lifetimeGroups, name));
			freshModule = freshAssembly.module;
		}
		var backendAssemblyDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterSnapshots = AllocationMeter.sample();
		if (token != null)
			token.check();
		var allocationBeforeSections = AllocationMeter.sample();
		// Every HashLink build is written as module sections, which the loader links and numbers itself: a function's index is its
		// index there. A plain build keeps its sections in the lowered cache, a live one with the published functions; a compile that
		// keeps no session memoizes none for a next build.
		var written = compiler.backend.hl.HlSectionWriter.write(assembly.module, modules, declarations,
			std.compression.Lz4Block.FAST,
			context.options.checkReuse, previousSections, context.livePatching || session != null,
			context.livePatching, manifestPlan, assembly.manifestDigests);
		if (plainBuild && queries != null) {
			loweredTables = candidateAssembler.loweredTables;
			sections = written.cache;
			queries.storedSections.record(written.cache);
			if (written.manifest != null)
				queries.storedManifest.record(written.manifest);
			else
				queries.storedManifest.invalidate();
		}
		// Only the live assembler survives to compare section digests for a patch.
		if (!plainBuild)
			candidateAssembler.wroteSections(assembly.unchanged, written.cache, written.written);
		// Not in the session's first build: a server packs it once its requester has the answer, and a next build packs it before
		// it starts (`SessionState.packBodies`), so packing here would only delay the first answer.
		if (plainBuild && context.state.compiledOnce && session != null && !session.packedBetweenBuilds)
			packLowered(new compiler.core.Lz4Scratch());
		if (context.options.checkReuse)
			checkBuildId(written.bytes, written.buildId);
		if (freshModule != null) {
			var afresh = compiler.backend.hl.HlSectionWriter.write(freshModule, modules, declarations,
				std.compression.Lz4Block.FAST,
				false,
				null, false);
			if (!afresh.bytes.sameBytes(written.bytes)) {
				var detail = 'sections ${written.written.length} vs ${afresh.written.length}';
				var count = written.written.length < afresh.written.length
					? written.written.length : afresh.written.length;
				for (i in 0...count) {
					var ws = written.written[i], as = afresh.written[i];
					if (ws.path != as.path || ws.bytes.compare(as.bytes) != 0) {
						var fnDiff = "";
						for (fi in 0...assembly.module.functions.length) {
							var fname = assembly.module.functionNames[fi];
							if (fname != null && fname.startsWith(ws.path)) {
								var wf = assembly.module.functions[fi],
									af = freshModule.functions[fi],
									d = compiler.backend.hl.HlFunctionEquality.difference(wf, af, false);
								if (d != null) {
									fnDiff = ', fn $fname ($d)';
									break;
								}
							}
						}
						detail =
							'section ${ws.path} (${ws.bytes.length} vs ${as.path} ${as.bytes.length} bytes$fnDiff)';
						break;
					}
				}
				throw new InternalError('--check-reuse: the sections of a build with ${candidateAssembler.reusedFunctions} functions kept from the last build differ from the sections of one lowered afresh ($detail)');
			}
		}
		// Linked as the sections the last indices were made from, they are those indices again.
		var hlCaches = AllBackendSessionCaches.of(session),
			last = hlCaches == null ? null : hlCaches.hlLinkedIndices,
			kept = last == null ? null : last.indices,
			relinked = last == null || written.relinked || previousSections == null
				|| last.sections != previousSections,
			sectionsEncoded = written.encoded + " of " + written.sections + " (" + written.changed + " changed)",
			sections = written.bytes;
		var functionIndices:Map<String, Int> = relinked || kept == null ? linkedIndices(assembly.functionIndices,
			written.linkedIndices, kept) : kept;
		if (session != null)
			if (hlCaches != null) hlCaches.hlLinkedIndices = {indices: functionIndices, sections: written.cache};
		var allocationBeforePatch = AllocationMeter.sample();
		// The assembler can also fall back to a fresh module on its own (a new runtime native moves every slot), and a patch is
		// only meaningful against the layout the running module has.
		var patchBytes = (reloadReasons.length > 0 || assembly.requiresReload
			|| assembly.changedFunctions.length == 0) ? null : sectionPatch(context, assembly,
			baseAssembler.sectionDigests,
			written.written, declarations, modules);
		if (patchBytes != null && context.options.checkReuse)
			checkFirstReach(baseAssembler, candidateAssembler, written.written, declarations, modules);
		var allocationAfterPatch = AllocationMeter.sample();
		// A plain build starts every assembly from a fresh HlModuleAssembler and keeps its reuse state in `loweredTables`,
		// `sections`, and `queries.lowered`, so keeping `candidateAssembler` would only retain dead symbol/function tables.
		var keptAssembler = plainBuild ? new HlModuleAssembler() : candidateAssembler;
		assembler = keptAssembler;
		compiler.backend.hl.HlOpportunityCensus.report(assembly.module, assembly.functionIndices, sections,
			context.options.irCensus);
		return {
			artifact: HashLinkBuild({
				module: assembly.module,
				functionIndices: functionIndices,
				runtimeIdentity: HlRuntimeIdentity.encode(context.moduleId, assembly.revision,
					functionIndices.exists(HlRuntimeIdentity.INITIALIZER)),
				patchBytes: patchBytes,
				sections: sections,
				buildId: written.buildId
			}),
			backendState: new HlBuildState(keptAssembler),
			abi: HlAbiBaseline.wrap(nextAbi),
			reloadReasons: reloadReasons,
			changedFunctions: assembly.changedFunctions,
			requiresReload: assembly.requiresReload,
			unchanged: assembly.unchanged,
			baseRevision: assembly.baseRevision,
			revision: assembly.revision,
			moduleFunctions: assembly.module.functions.length,
			moduleNatives: assembly.module.natives.length,
			linkedFunctions: candidateAssembler.reusedFunctions,
			movedFunctions: candidateAssembler.movedFunctions,
			sectionsEncoded: sectionsEncoded,
			timings: {
				cachePreparationMs: assembly.cachePreparationMs,
				loweringMs: assembly.loweringMs,
				publicationMs: assembly.publicationMs,
				verificationMs: assembly.verificationMs,
				metadataMs: assembly.metadataMs,
				functionLoweringMs: assembly.functionLoweringMs,
				debugAssemblyMs: assembly.debugAssemblyMs,
				lowerFinalizationMs: assembly.lowerFinalizationMs
			},
			assemblerCopyMs: assemblerCopiedAt - abiPlanningDoneAt,
			snapshotAttachmentMs: backendAssemblyDoneAt - assembledAt,
			abiPlanningDoneAt: abiPlanningDoneAt,
			backendAssemblyDoneAt: backendAssemblyDoneAt,
			patchEncodingDoneAt: Clock.unixTime() * 1000.0,
			allocationPhases: [
				AllocationMeter.delta("abi", allocationAtStart, allocationAfterAbi),
				AllocationMeter.delta("assembler-copy", allocationAfterAbi, allocationAfterCopy),
				AllocationMeter.delta("backend-assembly", allocationAfterCopy, allocationAfterAssembly),
				AllocationMeter.delta("source-snapshots", allocationAfterAssembly, allocationAfterSnapshots),
				AllocationMeter.delta("sections", allocationBeforeSections, allocationBeforePatch),
				AllocationMeter.delta("patch", allocationBeforePatch, allocationAfterPatch)
			].concat(assembly.allocationPhases)
		};
	}

	/**
	 * A fresh layout for the same module identity. It continues the revision count: the module it replaces is still running, and
	 * a revision number that starts over would look like an older build of it.
	 */
	static function freshLayout(previous:HlModuleAssembler):HlModuleAssembler {
		var fresh = new HlModuleAssembler();
		fresh.continueRevisions(previous.lastRevision());
		return fresh;
	}

	/**
	 * HLP 14 from the running module's sections (`acknowledged`, their digests by path) to `written`: the sections whose bytes
	 * changed, the paths the build no longer has, and the renames, guards and
	 * migrations, each keyed by the section of its name.
	 */
	static function sectionPatch(context:CompilationContext,
			assembly:compiler.backend.hl.incremental.HlModuleAssembler.HlAssemblyResult,
			acknowledged:Map<String, String>, written:Array<compiler.backend.hl.HlSectionWriter.HlWrittenSection>,
			declarations:compiler.semantic.DeclarationOwners,
			modules:Map<String, Int>):Bytes {
		inline function key(name:String):compiler.backend.hl.HlSectionPatch.HlSectionKey
			return {module: compiler.backend.hl.HlSectionWriter.homeOf(name, declarations, modules), member: name};
		var present:Map<String, Bool> = [for (section in written) section.path => true],
			removed = [for (path in acknowledged.keys()) if (!present.exists(path)) path],
			layout = assembly.objectLayout,
			replaced = [for (section in written) if (acknowledged.get(section.path) != section.digest) section];
		std.Comparison.sort(removed);
		return compiler.backend.hl.HlSectionPatch.encode(context.moduleId, assembly.baseRevision,
			assembly.revision,
			{replaced: [for (section in replaced) {
				path: section.path,
				bytes: section.bytes
			}],
			removed: removed,
			renames: [for (rename in assembly.renames) {
		// A class value is in the section of its class.
		module: key(rename.from.startsWith(compiler.backend.hl.incremental.HlSymbolTable.CLASS_VALUE)
			? rename.from.removePrefix(compiler.backend.hl.incremental.HlSymbolTable.CLASS_VALUE)
			: rename.from).module,
			from: rename.from,
			to: rename.to}],
			guards: [for (guard in assembly.guards) {
				key: key(guard.name),
				description: guard.description
			}],
			migrations: layout == null ? [] : [for (migration in layout.migrations) {
				type: key(migration.className),
				initializer: key(migration.initializer)
			}]});
	}

	/**
	 * `--check-reuse` of the build id, which digests what precedes the sections only: across this session's builds it changes
	 * exactly when the module's bytes do, as their SHA-256 would.
	 */
	function checkBuildId(bytes:std.bytes.SegmentedBytes, buildId:String):Void {
		var content = std.crypto.Sha256.digest(bytes.toBytes()).toHex(),
			knownId = buildIdsByContent.get(content),
			knownContent = contentsByBuildId.get(buildId);
		if ((knownId != null && knownId != buildId) || (knownContent != null && knownContent != content))
			throw new InternalError('--check-reuse: build id $buildId does not follow the module\'s bytes ($content)');
		buildIdsByContent.set(content, buildId);
		contentsByBuildId.set(buildId, content);
	}

	/**
	 * `--check-reuse` of a live patch: every function the running module has no slot for, which this build reaches first, is in a
	 * section the patch replaces, so the runtime links it (docs/design/LIVE_PRUNING.md, "Live `--check-reuse`"). Its lowering is
	 * of the final IR the frontend checked against a fresh build, and every function kept as lowered is lowered again and compared
	 * (`HlLower.verifyKept`).
	 */
	static function checkFirstReach(base:HlModuleAssembler, candidate:HlModuleAssembler,
			written:Array<compiler.backend.hl.HlSectionWriter.HlWrittenSection>,
			declarations:compiler.semantic.DeclarationOwners,
			modules:Map<String, Int>):Void {
		var acknowledged = base.sectionDigests,
			replaced:Map<String, Bool> = [
				for (section in written)
					if (acknowledged.get(section.path) != section.digest) section.path => true
			];
		for (name in candidate.cache.slots)
			if (!base.cache.userSlots.exists(name)
				&& !replaced.exists(compiler.backend.hl.HlSectionWriter.homeOf(name, declarations, modules)))
				throw new InternalError('--check-reuse: $name, which the running module has no code for, is in no section the patch replaces');
	}

	/** Records the files `code`'s debug locations are placed in (`placedFiles`). */
	function notePlacedFiles(code:HlCode,
			?plan:compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan):Void {
		var files:Map<String, Bool> = [], sources = code.sources;
		// Anchors are dense indices into `code.sources`, so mark each anchor once before hashing its path.
		var seenAnchors:Array<Bool> = [], lastAnchor = -1, last:Null<String> = null;
		inline function noteAnchor(anchor:Int):Void {
			if (anchor == lastAnchor)
				return;
			lastAnchor = anchor;
			if (anchor >= 0 && anchor < seenAnchors.length && seenAnchors[anchor])
				return;
			if (anchor >= 0) {
				if (anchor >= seenAnchors.length)
					seenAnchors.resize(anchor + 1 + (anchor >> 2));
				seenAnchors[anchor] = true;
			}
			var path = sources.path(anchor);
			if (path != last) {
				last = path;
				files.set(path, true);
			}
		}
		if (plan != null) {
			for (id in 0...plan.manifest.sections.length)
				if (!plan.dirtySections[id])
					for (path in plan.manifest.sections[id].filePaths)
						files.set(path, true);
			for (position in plan.dirtyPositions)
				for (anchor in code.functions[position].anchors())
					noteAnchor(anchor);
		} else if (snapshotCache != null && snapshotCache.functions == code.functions) {
			// `attachSourceTexts` already maintained the exact active anchor set across `code.functions`.
			for (anchor in snapshotCache.anchorCounts.keys())
				noteAnchor(anchor);
		} else {
			for (fn in code.functions)
				for (anchor in fn.anchors())
					noteAnchor(anchor);
		}
		placedFiles = files;
	}

	/** Gives `code` the build's texts its lines are in (`HlCode.sourceTexts`), and with `snapshots` its snapshots of them. */
	static function attachSourceTexts(context:CompilationContext, code:HlCode, snapshots:Bool,
			?plan:compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan,
			?cache:HlSnapshotAnchorCache):Null<HlSnapshotAnchorCache> {
		if (plan != null && plan.dirtyCount == 0)
			return cache;
		var referenced:Map<Int, Bool> = [], referencedPaths:Map<String, Bool> = [], sources = code.sources;
		var nextCache = cache;
		// A function keeps its anchors (`HlFunction.anchors`), so a function kept from the last build
		// adds its few anchors, not a walk of its locations.
		inline function reference(fn:compiler.backend.hl.HlFunction):Void
			for (anchor in fn.anchors()) {
				var hash = sources.hash(anchor);
				if (hash != 0)
					referenced.set(hash, true);
			}
		if (plan != null) {
			for (id in 0...plan.manifest.sections.length)
				if (!plan.dirtySections[id])
					for (path in plan.manifest.sections[id].filePaths)
						referencedPaths.set(path, true);
			for (position in plan.dirtyPositions)
				reference(code.functions[position]);
		} else {
			var fns = code.functions, relocations = code.relocations;
			var counts:Map<Int, Int>;
			if (cache != null) {
				var prevFns = cache.functions;
				var minLen = fns.length < prevFns.length ? fns.length : prevFns.length;
				var dirty:Null<Array<Int>> = null;
				if (relocations != null && relocations.changed != null && relocations.extended != 0
					&& cache.serial == relocations.extended && code.functionNames == cache.functionNames
					&& fns.length == prevFns.length) {
					for (i in relocations.changed)
						if (fns[i] != prevFns[i]) {
							if (dirty == null)
								dirty = [];
							dirty.push(i);
						}
				} else {
					for (i in 0...minLen)
						if (fns[i] != prevFns[i]) {
							if (dirty == null)
								dirty = [];
							dirty.push(i);
						}
				}
				if (dirty == null && fns.length == prevFns.length) {
					counts = cache.anchorCounts;
					nextCache = {
						serial: relocations == null ? 0 : relocations.serial,
						functionNames: code.functionNames,
						functions: fns,
						anchorCounts: counts
					};
				} else {
					counts = cache.anchorCounts.copy();
					inline function addAnchors(fn:compiler.backend.hl.HlFunction):Void
						for (anchor in fn.anchors())
							counts.set(anchor, (counts.get(anchor) ?? 0) + 1);
					inline function removeAnchors(fn:compiler.backend.hl.HlFunction):Void
						for (anchor in fn.anchors()) {
							var next = (counts.get(anchor) ?? 0) - 1;
							if (next <= 0)
								counts.remove(anchor);
							else
								counts.set(anchor, next);
						}
					if (dirty != null)
						for (i in dirty) {
							removeAnchors(prevFns[i]);
							addAnchors(fns[i]);
						}
					for (i in minLen...prevFns.length)
						removeAnchors(prevFns[i]);
					for (i in minLen...fns.length)
						addAnchors(fns[i]);
					nextCache = {
						serial: relocations == null ? 0 : relocations.serial,
						functionNames: code.functionNames,
						functions: fns,
						anchorCounts: counts
					};
				}
			} else {
				counts = [];
				for (fn in fns)
					for (anchor in fn.anchors())
						counts.set(anchor, (counts.get(anchor) ?? 0) + 1);
				nextCache = {
					serial: relocations == null ? 0 : relocations.serial,
					functionNames: code.functionNames,
					functions: fns,
					anchorCounts: counts
				};
			}
			for (anchor in counts.keys()) {
				var hash = sources.hash(anchor);
				if (hash != 0)
					referenced.set(hash, true);
			}
		}
		var byHash:Map<Int, Bytes> = [], pathsByHash:Map<Int, Array<String>> = [];
		for (state in context.state.modules) {
			var source = state.source, hash = source.contentHash();
			if (!referenced.exists(hash) && !referencedPaths.exists(source.path))
				continue;
			var content = source.bytes, existing = byHash.get(hash);
			if (existing != null && existing.compare(content) != 0)
				throw new InternalError('Source snapshot hash collision for ${source.path}');
			byHash.set(hash, content);
			var paths = pathsByHash.get(hash);
			if (paths == null)
				pathsByHash.set(hash, [source.path]);
			else {
				paths.push(source.path);
				std.Comparison.sort(paths);
			}
		}
		code.sourceTexts = [for (hash => content in byHash) {
			sourceHash: hash, paths: pathsByHash.get(hash) ?? [], content: content
		}];
		code.sourceTexts.sort((left, right) -> left.sourceHash < right.sourceHash ? -1 : left.sourceHash
			> right.sourceHash ? 1 : 0);
		if (snapshots && code.sourceTexts.length > 0) {
			code.sourceSnapshots = code.sourceTexts;
			code.debugSections.push(compiler.backend.hl.HlCode.HlDebugSection.lazy(HlWriter.SOURCE_SNAPSHOTS, 1, 0,
				() -> HlWriter.encodeSourceSnapshots(code.sourceSnapshots), std.compression.Lz4Block.FAST));
		}
		return nextCache;
	}

	/** Lets go of what a plain build's module was assembled from: the assembler's scratch and, unless the IR was asked for, `programs`. */
	static function releaseAssembled(context:CompilationContext, assembler:HlModuleAssembler,
			programs:Array<IrProgram>):Void {
		assembler.releaseAfterPlainAssembly(assembler.queries != null);
		if (context.keepsIr())
			return;
		for (program in programs) {
			program.functions = [];
			program.objects = [];
			program.enums = [];
			program.interfaces = [];
			program.staticFields = [];
			program.index = null;
			program.nonNullFields = null;
		}
	}

	/**
	 * Whether any clean section in `plan` gained or lost a text of `code.sourceTexts` compared to what the stored manifest
	 * recorded for it.
	 */
	static function cleanSectionTextsChanged(code:HlCode,
			plan:compiler.backend.hl.persistence.HlSectionManifest.HlManifestPlan, modules:Map<String, Int>,
			declarations:compiler.semantic.DeclarationOwners):Bool {
		var byHash:Map<Int, String> = [];
		for (module => hash in modules) {
			var existing = byHash.get(hash);
			if (existing == null
				|| compiler.ir.pipeline.StaticInitializationOrder.compareModules(module, existing) < 0)
				byHash.set(hash, module);
		}
		var manifest = plan.manifest;
		var sectionIds:Map<String, Int> = [for (id in 0...manifest.sections.length) manifest.sections[id].path => id];
		var actual:Array<Array<Int>> = [for (_ in 0...manifest.sections.length) []];
		for (snapshot in code.sourceTexts) {
			var mod = byHash.get(snapshot.sourceHash),
				path = mod == null ? compiler.backend.hl.HlSectionWriter.SHARED_SECTION
					: compiler.backend.hl.HlSectionWriter.homeOf(mod, declarations, modules),
				id = sectionIds.get(path);
			if (id == null)
				return true;
			actual[id].push(snapshot.sourceHash);
		}
		for (id in 0...manifest.sections.length) {
			if (plan.dirtySections[id])
				continue;
			var expected = manifest.sections[id].textHashes, got = actual[id];
			if (expected.length != got.length)
				return true;
			for (i in 0...expected.length)
				if (expected[i] != got[i])
					return true;
		}
		return false;
	}

	/** Trim declaration tables for a plain build whose functions were already pruned in `IrPipeline`. */
	static function preparePlain(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			queries:Null<HlFunctionQueries>,
			?programChange:compiler.ir.pipeline.IrFunctionStages.ProgramChange):{
				program:IrProgram,
				regenerated:Array<String>,
				change:Null<compiler.ir.pipeline.IrFunctionStages.ProgramChange>
			} {
		var run = programChange == null ? null : programChange.outputRun(ir.functions.length);
		var plain = HlPlainBuild.trim(ir, context.options.checkReuse, queries, run),
			present = new compiler.core.Symbol.SymbolMap<Bool>();
		// Only the regenerated functions are looked for: an edit regenerates a few of the program's.
		for (name in regenerated)
			present.set(compiler.core.Symbol.SymbolTable.intern(name), false);
		for (fn in plain.functions) {
			var symbol = fn.symbol.symbolId();
			if (present.exists(symbol))
				present.set(symbol, true);
		}
		var names =
			[for (name in regenerated) if (present.get(compiler.core.Symbol.SymbolTable.intern(name)) == true) name];
		return {program: plain, regenerated: names, change: ir.reachedNatives != null ? programChange : null};
	}

	public function withoutPatch(artifact:BackendArtifact):BackendArtifact
		return switch artifact {
			case HashLinkBuild(build): HashLinkBuild({
				module: build.module,
				functionIndices: build.functionIndices,
				runtimeIdentity: build.runtimeIdentity,
				patchBytes: null,
				sections: build.sections,
				buildId: build.buildId
			});
			case WasmBuild(_) | HashLinkCBuild(_): artifact;
		};

	public function patchSize(result:BackendAssemblyResult):Int
		return switch result.artifact {
			case HashLinkBuild(build):
				var patch = build.patchBytes;
				patch == null ? 0 : patch.length;
			case WasmBuild(_) | HashLinkCBuild(_): 0;
		};

	public function supportsRetraction():Bool
		return true;

	public function liveRevision():Int
		return assembler.lastRevision();

	public function continueAfterRetraction(latest:Int):BackendSession {
		var copied = assembler.copy();
		// The refused revisions were published; their numbers stay used.
		copied.continueRevisions(latest);
		return over(copied);
	}

	public function liveInitializers(generator:compiler.ir.gen.IrGenerator,
			typed:compiler.types.TypedAst.TypedProgram):Array<compiler.ir.IrFunction> {
		if (!assembler.isPublished())
			return [];
		final published = assembler;
		return compiler.ir.pipeline.IrProgramAssembler.liveInitializersFrom(generator, typed,
			name -> published.publishedObject(name),
			(name, field) -> published.publishedField(name, field));
	}

	public function captureLivePositions(context:CompilationContext, cached:Array<compiler.ir.IrFunction>,
			ir:compiler.ir.Ir.IrProgram):Void {
		if (!context.livePatching)
			return;
		var session = context.session,
			texts:Map<String, String> = [for (state in context.state.modules) state.source.path => state.source.text],
			sources = context.sourceAnchors(),
			abi = session == null ? null : {var c = AllBackendSessionCaches.of(session);
		c == null ? null : c.hlFunctions.abi;
		},
			found:Map<String, compiler.abi.PositionalName.PositionalPlace> = [];
		for (fn in cached)
			if (compiler.abi.PositionalName.is(fn.name)) {
				var place = compiler.abi.PositionalName.placeOf(fn, sources, abi == null ? null : abi.places, found),
					parsed = compiler.abi.PositionalName.parsePlace(place);
				if (place == null || parsed == null)
					continue;
				var text = texts.get(parsed.path);
				if (text == null)
					continue;
				ir.positionalPlaces.set(fn.name, place);
				ir.positionalSources.set(parsed.path, text);
			}
		if (abi != null)
			abi.places = found;
	}
	public function retainedBytes():Int return 0;
}

typedef HlSnapshotAnchorCache = {
	final serial:Int;
	final functionNames:Array<String>;
	final functions:Array<compiler.backend.hl.HlFunction>;
	final anchorCounts:Map<Int, Int>;
}
