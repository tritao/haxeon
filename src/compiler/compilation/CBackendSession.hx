package compiler.compilation;

import compiler.abi.RuntimeAbi;
import compiler.backend.BackendTarget;
import compiler.backend.c.CBuildManifest;
import compiler.backend.c.CModule;
import compiler.backend.c.CRuntimeNatives;
import compiler.backend.c.HlcDirectory;
import compiler.backend.c.HlcFile;
import compiler.backend.hl.incremental.HlPlainBuild;
import compiler.compilation.AllBackendsRegistry.AllBackendSessionCaches;
import compiler.compilation.BackendSession.BackendRetainedStore;
import compiler.compilation.CodegenBackendSession.BackendAssemblyResult;
import compiler.compilation.CodegenBackendSession.BackendTimings;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.ir.Ir.IrProgram;
import std.time.Clock;

/**
 * The C backend of a compilation session (`--target=hlc`, docs/design/AOT_BACKEND.md). A build assembles the program as a
 * plain HashLink build does, which decides every type, layout, global and slot the runtime sees, then lowers the program that
 * assembly lowered to C against the same symbol table. Nothing is kept between builds yet: each build is revision 1 of a fresh
 * program, and a C build is made incremental by the files it leaves unchanged, not by reuse in the session.
 */
class CBackendSession implements CodegenBackendSession {
	public function new() {}

	public function backendTarget():BackendTarget
		return HashLinkC;

	public function auditByAssembling(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			token:Null<CancellationToken>):Void
		assemble(context, ir, regenerated, token);

	public function retainedStores():Array<BackendRetainedStore>
		return [];

	public function readsEveryFunction():Bool
		return true;

	public function forCandidate():BackendSession
		return new CBackendSession();

	public function environmentKey(context:CompilationContext):String
		return "hlc:" + context.options.key() + ",locals:" + namesLocals(context) + ",sources:" + context.sourcesKey()
			+ ",lifetimes:"
			+ compiler.semantic.LifetimeGroups.key(context.state.lifetimeGroups);

	/** Whether the C names Haxe locals for a native debugger (`CModule.debugLocals`). */
	static inline function namesLocals(context:CompilationContext):Bool
		return context.developmentMetadata || context.nativeDebugInfo;

	public function lowerIr(context:CompilationContext, ir:IrProgram):IrProgram
		return ir;

	public function assemble(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			token:Null<CancellationToken>):BackendAssemblyResult {
		var allocationAtStart = AllocationMeter.sample();
		var abi = RuntimeAbi.describe(ir), abiPlanningDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterAbi = AllocationMeter.sample();
		var session = context.session,
			hlCaches = compiler.compilation.AllBackendsRegistry.AllBackendSessionCaches.of(session),
			manifestStore = hlCaches == null ? null : hlCaches.storedHlcManifest;
		var manifestDigest = manifestStore != null ? CBuildManifest.computeDigest(ir,
			context.options.inlineAllocation, namesLocals(context), context.sourcesKey(),
			context.state.lifetimeGroups) : null;
		var previousManifest = manifestStore != null ? manifestStore.current() : null;
		var manifestHit = (previousManifest != null && manifestDigest != null
			&& previousManifest.matches(manifestDigest, ir.functions)) ? previousManifest : null;
		if (manifestHit != null && !context.options.checkReuse) {
			var cachedFiles = manifestHit.files();
			var builtAt = Clock.unixTime() * 1000.0;
			if (token != null)
				token.check();
			return {
				artifact: new HlcArtifact(cachedFiles),
				backendState: null,
				abi: compiler.compilation.AllBackendsRegistry.HlAbiBaseline.wrap(abi),
				reloadReasons: [],
				changedFunctions: [],
				requiresReload: false,
				unchanged: false,
				baseRevision: 0,
				revision: 1,
				moduleFunctions: manifestHit.moduleFunctions,
				moduleNatives: manifestHit.moduleNatives,
				linkedFunctions: manifestHit.reusedFunctions,
				movedFunctions: 0,
				timings: noTimings,
				abiPlanningDoneAt: abiPlanningDoneAt,
				backendAssemblyDoneAt: builtAt,
				patchEncodingDoneAt: builtAt,
				assemblerCopyMs: 0.0,
				snapshotAttachmentMs: 0.0,
				allocationPhases: [
					AllocationMeter.delta("abi", allocationAtStart, allocationAfterAbi),
					AllocationMeter.delta("hlc-manifest-reuse", allocationAfterAbi, AllocationMeter.sample())
				]
			};
		}
		var hlCaches = compiler.compilation.AllBackendsRegistry.AllBackendSessionCaches.of(session),
			plain = HlPlainBuild.trim(ir, context.options.checkReuse, hlCaches == null ? null : hlCaches.hlFunctions),
			assembler = HlPlainBuild.assembler(false);
		CRuntimeNatives.ensure(plain);
		assembler.keepsProgram = true;
		assembler.layoutOnly = true;
		assembler.sources = context.sourceAnchors();
		var assembly = assembler.assemble(plain, [for (fn in plain.functions) fn.name], Patch);
		var assembledAt = Clock.unixTime() * 1000.0, allocationAfterAssembly = AllocationMeter.sample();
		if (token != null)
			token.check();
		assembly.module.assignLifetimes(name -> compiler.semantic.LifetimeGroups.groupOf(context.state.lifetimeGroups,
			name));
		var program = assembler.lastProgram;
		if (program == null)
			throw new compiler.core.InternalError("The HashLink assembly kept no program for the C backend");
		var hlcModule = new CModule(assembly.module, assembler.symbols, program, assembly.functionIndices,
			context.options.inlineAllocation, namesLocals(context));
		// A session keeps the files for its next build (`reuse`, the stored manifest); without one nothing reads them again.
		var directory = session == null ? context.cDirectory : null;
		var files = hlcModule.emit(hlCaches == null ? null : hlCaches.storedHlcUnits, context.options.checkReuse,
			directory == null ? null : new HlcDirectory(directory));
		if (manifestHit != null && context.options.checkReuse) {
			var diff = filesDifference(manifestHit.files(), files);
			if (diff != null)
				throw new compiler.core.InternalError('--check-reuse: cached HLC manifest output differs from fresh lowering ($diff)');
		}
		if (manifestStore != null && manifestDigest != null) {
			if (manifestHit != null)
				manifestStore.record(manifestHit);
			else
				manifestStore.record(new CBuildManifest(CBuildManifest.FORMAT, manifestDigest,
					ir.functions.copy(), assembly.module.functions.length, assembly.module.natives.length,
					hlcModule.reusedFunctions + hlcModule.loweredFunctions, files));
		}
		var builtAt = Clock.unixTime() * 1000.0;
		return {
			artifact: new HlcArtifact(files),
			backendState: null,
			abi: compiler.compilation.AllBackendsRegistry.HlAbiBaseline.wrap(abi),
			reloadReasons: [],
			changedFunctions: [],
			requiresReload: false,
			unchanged: false,
			baseRevision: 0,
			revision: 1,
			moduleFunctions: assembly.module.functions.length,
			moduleNatives: assembly.module.natives.length,
			linkedFunctions: hlcModule.reusedFunctions,
			movedFunctions: 0,
			timings: {
				cachePreparationMs: assembly.cachePreparationMs,
				loweringMs: assembly.loweringMs,
				publicationMs: builtAt - assembledAt,
				verificationMs: assembly.verificationMs,
				metadataMs: assembly.metadataMs,
				functionLoweringMs: assembly.functionLoweringMs,
				debugAssemblyMs: 0.0,
				lowerFinalizationMs: assembly.lowerFinalizationMs
			},
			abiPlanningDoneAt: abiPlanningDoneAt,
			backendAssemblyDoneAt: builtAt,
			patchEncodingDoneAt: builtAt,
			assemblerCopyMs: 0.0,
			snapshotAttachmentMs: 0.0,
			allocationPhases: [
				AllocationMeter.delta("abi", allocationAtStart, allocationAfterAbi),
				AllocationMeter.delta("backend-assembly", allocationAfterAbi, allocationAfterAssembly),
				AllocationMeter.delta("c-lowering", allocationAfterAssembly, AllocationMeter.sample())
			].concat(assembly.allocationPhases)
		};
	}

	/** The last build's result for a build with its inputs: the same C sources. */
	public function reuse(previous:BackendAssemblyResult, at:Float):BackendAssemblyResult
		return {
			artifact: previous.artifact,
			backendState: null,
			abi: previous.abi,
			reloadReasons: [],
			changedFunctions: [],
			requiresReload: false,
			unchanged: true,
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

	public function difference(previous:BackendAssemblyResult, fresh:BackendAssemblyResult):Null<String>
		return filesDifference(HlcArtifact.of(previous.artifact).files, HlcArtifact.of(fresh.artifact).files);

	static function filesDifference(left:Array<HlcFile>, right:Array<HlcFile>):Null<String> {
		if (left.length != right.length)
			return "C file count " + left.length + " -> " + right.length;
		for (index in 0...left.length)
			if (!left[index].same(right[index]))
				return "C file " + right[index].path + " differs";
		return null;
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

	public function clearSnapshotCache():Void {}
	public function supportsRetraction():Bool return false;
	public function liveRevision():Int return 0;
	public function continueAfterRetraction(latest:Int):BackendSession return this;
	public function compacting():BackendSession throw new compiler.core.InternalError("Compacting a module is a HashLink operation");
	public function liveInitializers(generator:compiler.ir.gen.IrGenerator,
			typed:compiler.types.TypedAst.TypedProgram):Array<compiler.ir.IrFunction> return [];
	public function captureLivePositions(context:CompilationContext, cached:Array<compiler.ir.IrFunction>,
			ir:compiler.ir.Ir.IrProgram):Void {}
	public function packLowered(scratch:compiler.core.Lz4Scratch):Void {}
}
