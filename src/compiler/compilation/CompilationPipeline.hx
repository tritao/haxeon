package compiler.compilation;

import compiler.CodegenCompiler.BaseCompileResult;
import compiler.compilation.BackendArtifact;
import compiler.compilation.CodegenBackendSession.AssembledBackend;
import compiler.compilation.CodegenBackendSession.CodegenBackendSessions;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.ErrorStream;
import compiler.core.HostEnv;
import compiler.core.InternalError;
import compiler.ir.Ir.IrType;
import compiler.modules.ModuleState;
import compiler.types.TypeRegistry;
import compiler.types.Typer;
import compiler.types.Typer.TyperPhaseMetrics;
import runtime.ValueText;
import std.time.Clock;

/** Executes the mutable frontend, IR, ABI-planning, and backend candidate phases. */
class CompilationPipeline {
	/**
	 * Writes why an incremental compile redid its work to the compiler's standard error (the worker's log): how many artifacts
	 * each kind of invalidation selected, a sample of them, and how many functions were retyped and regenerated. An edit that
	 * retypes far more than it should shows up here as one kind of invalidation with a large count. Enabled by
	 * `HAXEON_EXPLAIN_INVALIDATION`; see docs/internals/BENCHMARKS.md.
	 */
	public static function explainInvalidation(invalidations:Array<compiler.semantic.Invalidation.InvalidatedArtifact>,
			retyped:Array<String>,
			regenerated:Array<String>):Void {
		var counts:Map<String, Int> = [];
		for (artifact in invalidations) {
			var reason = artifact.reasons[0],
				key = ValueText.of(reason.kind) + (reason.via == null ? "" : " via " + reason.via);
			counts.set(key, (counts.get(key) ?? 0) + 1);
		}
		ErrorStream.write("invalidation: " + invalidations.length + " artifacts, retyped " + retyped.length
			+ "\n");
		ErrorStream.write("  regenerated " + regenerated.length + ": " + regenerated.slice(0, 6) + "\n");
		for (key => count in counts)
			ErrorStream.write("  " + count + " " + key + "\n");
		for (artifact in invalidations.slice(0, 12))
			ErrorStream.write("  e.g. " + artifact.artifact + " <- " + artifact.reasons[0].kind + " "
				+ artifact.reasons[0].cause + "\n");
	}

	/** How many of the bodies a loaded query store held this session decoded, of how many; null when it loaded none. */
	static function storedBodiesDecoded(context:CompilationContext):Null<String> {
		var table = context.state.storedFunctions;
		if (table.storedBodies == 0)
			return null;
		var by = table.decodedByReader();
		return table.decodedBodies + " of " + table.storedBodies + (by == "" ? "" : " [" + by + "]");
	}

	public static function compile(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>,
			transactionStartedAt:Float, snapshotDoneAt:Float, frontendStartedAt:Float, indexSemantics = true,
			?publicationBaseline:compiler.compilation.CompilerPublication.PublishedBaseline):BaseCompileResult {
		var indexSemantics = indexSemantics ?? true;
		// What the last build's stages kept, and the bodies it left unpacked, when its host had no moment between the builds to
		// pack them (`CompilerSession.betweenBuilds`).
		var keeping = context.session;
		if (keeping != null) {
			keeping.stageMemos.pack();
			context.state.packBodies();
			keeping.bodiesToPack = true;
		}
		var parsedBefore = context.modulesParsed, functions = context.state.storedFunctions;
		// Each stored body decoded is counted by what read it first (`IrFunctionTable.readBy`): the IR stages name themselves.
		functions.readBy("frontend");
		var frontend = FrontendCompilation.run(context, entryModule, token, rollbackModules, frontendStartedAt, true,
			indexSemantics);
		var modules = context.state.modules;
		functions.readBy("backend");
		var frontendIr = frontend.ir,
			names = frontend.moduleNames,
			typedNew = frontend.typedProgram;
		if (frontendIr == null)
			throw new InternalError("Build frontend did not produce IR");
		var ir:compiler.ir.Ir.IrProgram = frontendIr;
		// The state is the candidate's, kept only if the build is.
		context.state.classIds = ir.classIds;
		var retyped = frontend.retyped,
			regenerated = frontend.regenerated,
			typerMetrics = frontend.typerMetrics;
		var frontendDoneAt = frontend.frontendDoneAt,
			frontendGraphDoneAt = frontend.frontendGraphDoneAt,
			typingLoweringDoneAt = frontend.typingLoweringDoneAt,
			irAssemblyDoneAt = frontend.irAssemblyDoneAt;
		// A build whose pipeline inputs equal the last plain build's reuses its module too, unless the compile checks its reuse
		// (`CompileOptions.checkReuse`) and assembles it again to compare.
		var session = CodegenBackendSessions.of(context.state.backend),
			backendKey = session.environmentKey(context),
			reusedFrom = frontend.reused,
			previousBackend = (reusedFrom != null
				&& reusedFrom.backendEnvironment == backendKey) ? AssembledBackend.unwrap(reusedFrom.backend) : null,
			checkingReuse = context.options.checkReuse,
			backendReused = previousBackend != null && !checkingReuse;
		var retention = context.retentionPolicy(true, indexSemantics);
		// A compile that keeps no session has let the typed program go once the IR tables were assembled.
		if (typedNew == null && !retention.releaseTypedAfterTables)
			throw new InternalError("Build frontend did not produce a typed program");
		var nativeTypeDescriptors = frontend.nativeTypeDescriptors;
		// A compile that keeps no session needs only the final IR from here on.
		if (retention.releaseTypedAfterTables) {
			frontend.typedProgram = null;
			typedNew = null;
			context.state.releaseRetained();
		}
		var backend = previousBackend != null && !checkingReuse ? session.reuse(previousBackend,
			irAssemblyDoneAt) : session.assemble(context, session.lowerIr(context, ir), regenerated, token);
		if (previousBackend != null && checkingReuse) {
			var difference = session.difference(previousBackend, backend);
			if (difference != null)
				throw new InternalError('--check-reuse: the module reused for equal pipeline inputs differs from a fresh assembly ($difference)');
		}
		var sessionScope = context.session, snapshot = sessionScope == null ? null : sessionScope.pipelineSnapshot;
		if (sessionScope != null && snapshot != null && !backendReused) {
			// A new object: the one in the compiler is the last successful build's, and a build that fails must leave it as it is.
			var next = new PipelineSnapshot(snapshot.inputs, snapshot.ir, snapshot.profile);
			next.backend = new AssembledBackend(backend);
			// Read again: what the assembly read can depend on the module it made (the files it placed positions in).
			next.backendEnvironment = session.environmentKey(context);
			sessionScope.pipelineSnapshot = next;
		}
		var nextAbi = backend.abi,
			reloadReasons = backend.reloadReasons,
			timings = backend.timings;
		var abiPlanningDoneAt = backend.abiPlanningDoneAt,
			backendAssemblyDoneAt = backend.backendAssemblyDoneAt,
			patchEncodingDoneAt = backend.patchEncodingDoneAt;
		var allocationBeforeFinalize = AllocationMeter.sample();
		context.state.lastTypedProgram = indexSemantics ? typedNew : null;
		context.state.lastProgramFacts = frontend.programFacts;
		var previousDeclarations = context.state.typedDeclarations;
		context.state.typedDeclarations = typedNew == null ? null
			: (previousDeclarations != null
			&& previousDeclarations.classes == typedNew.classes
			&& previousDeclarations.enums == typedNew.enums
			&& previousDeclarations.interfaces == typedNew.interfaces
			&& previousDeclarations.natives == typedNew.natives
			&& previousDeclarations.genericOwnerAliases == typedNew.genericOwnerAliases)
			? previousDeclarations : compiler.types.TypedDeclarations.of(typedNew);
		context.state.publishedAbi = nextAbi;
		context.state.rehydrationBaseline = null;
		for (name in names) {
			var state = modules.get(name);
			if (state == null)
				throw new InternalError('missing module "$name"');
			if (state.lastGoodRevision != state.revision) {
				state = context.state.writableState(name, rollbackModules);
				state.commitLastGood();
			}
		}
		context.state.compiledOnce = true;
		var finishedAt = Clock.unixTime() * 1000.0;
		var invalidationReasonCount = 0;
		for (artifact in frontend.invalidations)
			invalidationReasonCount += artifact.reasons.length;
		if (HostEnv.variable("HAXEON_EXPLAIN_INVALIDATION") != null)
			explainInvalidation(frontend.invalidations, retyped, regenerated);
		var allocationPhases = frontend.allocationPhases.concat(backend.allocationPhases),
			patchSize = switch backend.artifact {
				case HashLinkBuild(build):
					var patch = build.patchBytes;
					patch == null ? 0 : patch.length;
				case WasmBuild(_) | HashLinkCBuild(_): 0;
			};
		allocationPhases.push(AllocationMeter.delta("finalize", allocationBeforeFinalize, AllocationMeter.sample()));
		return {
			ir: ir,
			artifact: backend.artifact,
			retyped: retyped,
			invalidations: frontend.invalidations,
			regenerated: regenerated,
			changedFunctions: backend.changedFunctions,
			requiresReload: backend.requiresReload,
			reloadReasons: reloadReasons,
			moduleNames: names,
			nativeTypeDescriptors: nativeTypeDescriptors,
			unchanged: backend.unchanged
				&& (publicationBaseline == null
				|| (publicationBaseline.backendAvailable && publicationBaseline.revision == backend.revision)),
			baseRevision: publicationBaseline == null ? backend.baseRevision : publicationBaseline.revision,
			revision: backend.revision,
			metrics: {
				allocationPhases: allocationPhases,
				elapsedMs: finishedAt - transactionStartedAt,
				transactionSnapshotMs: snapshotDoneAt - transactionStartedAt,
				candidateSetupMs: frontendStartedAt - snapshotDoneAt,
				frontendMs: frontendDoneAt - frontendStartedAt,
				frontendGraphMs: frontendGraphDoneAt - frontendStartedAt,
				graphParseMs: frontend.graphParseMs,
				graphDependencyMs: frontend.graphDependencyMs,
				graphInitializationMs: frontend.graphInitializationMs,
				frontendTypedFunctions: frontend.frontendTypedFunctions,
				frontendStages: frontend.frontendStages,
				irPassCosts: frontend.irPassCosts,
				semanticAssemblyMs: frontendDoneAt - frontendGraphDoneAt,
				semanticAliasMs: frontend.semanticAliasMs,
				semanticCanonicalizationMs: frontend.semanticCanonicalizationMs,
				semanticContributionReuseMs: frontend.semanticContributionReuseMs,
				semanticContributionRebuildMs: frontend.semanticContributionRebuildMs,
				semanticInvalidationMs: frontend.semanticInvalidationMs,
				semanticAllocatedBytes: frontend.semanticAllocatedBytes,
				typingLoweringMs: typingLoweringDoneAt - frontendDoneAt,
				analysisMs: frontend.analysisMs,
				declarationMs: typerMetrics.declarationMs,
				shapeConnectionMs: typerMetrics.shapeConnectionMs,
				signatureTypingMs: typerMetrics.signatureTypingMs,
				typerSetupMs: typerMetrics.setupMs,
				typerNoReturnMs: typerMetrics.noReturnMs,
				typerMetadataMs: typerMetrics.metadataMs,
				typerClassBodiesMs: typerMetrics.classBodiesMs,
				typerFunctionBodiesMs: typerMetrics.functionBodiesMs,
				typerGeneratedMs: typerMetrics.generatedMs,
				bodyTransitionMs: typerMetrics.bodyTransitionMs,
				typerAssemblyMs: typerMetrics.assemblyMs,
				finalizationTransitionMs: typerMetrics.finalizationMs,
				irGenerationMs: frontend.irGenerationMs,
				irAssemblyMs: irAssemblyDoneAt - typingLoweringDoneAt,
				abiPlanningMs: abiPlanningDoneAt - irAssemblyDoneAt,
				backendAssemblyMs: backendAssemblyDoneAt - abiPlanningDoneAt,
				backendAssemblerCopyMs: backend.assemblerCopyMs,
				backendCachePreparationMs: timings.cachePreparationMs,
				backendLoweringMs: timings.loweringMs,
				backendPublicationMs: timings.publicationMs,
				backendSnapshotMs: backend.snapshotAttachmentMs,
				backendVerificationMs: timings.verificationMs,
				backendMetadataMs: timings.metadataMs,
				backendFunctionLoweringMs: timings.functionLoweringMs,
				backendDebugAssemblyMs: timings.debugAssemblyMs,
				backendFinalizationMs: timings.lowerFinalizationMs,
				patchEncodingMs: patchEncodingDoneAt - backendAssemblyDoneAt,
				finalizeMs: finishedAt - patchEncodingDoneAt,
				modules: names.length,
				retypedFunctions: retyped.length,
				invalidatedArtifacts: frontend.invalidations.length,
				scannedBodies: frontend.scannedBodies,
				factsMoved: context.state.declarationFacts.movedInBuild,
				modulesParsed: context.modulesParsed - parsedBefore,
				invalidationReasons: invalidationReasonCount,
				regeneratedFunctions: regenerated.length,
				changedFunctions: backend.changedFunctions.length,
				moduleFunctions: backend.moduleFunctions,
				moduleNatives: backend.moduleNatives,
				patchBytes: patchSize,
				reuse: reusedFrom == null ? "none (" + frontend.reuseMiss + ")" : backendReused ? "ir+module" : "ir",
				linkedFunctions: backend.linkedFunctions,
				movedFunctions: backend.movedFunctions,
				// A build that reused the last one's IR ran no stage, unless `--check-reuse` ran them to verify.
				stageRewrites: ((reusedFrom == null || checkingReuse)
					&& sessionScope != null) ? sessionScope.stageMemos.rewrites : 0,
				stageVisits: ((reusedFrom == null || checkingReuse)
					&& sessionScope != null) ? sessionScope.stageMemos.visits : null,
				sectionsEncoded: backend.sectionsEncoded,
				storedBodiesDecoded: storedBodiesDecoded(context),
				storedModulesRestored: context.state.storedModules.restoredReport()
			}
		};
	}
}
