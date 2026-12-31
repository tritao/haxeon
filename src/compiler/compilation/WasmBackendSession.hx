package compiler.compilation;

import compiler.backend.Backend.BackendOptions;
import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmFunctionMemo;
import compiler.backend.wasm.incremental.StoredWasmManifest;
import compiler.backend.wasm.incremental.WasmBuildManifest;
import compiler.backend.wasm.incremental.WasmPatch.WasmPatchArtifact;
import compiler.backend.wasm.incremental.WasmPatch.WasmPatchState;
import compiler.backend.wasm.lower.WasmIrLowering;
import compiler.compilation.BackendSession.BackendRetainedStore;
import compiler.compilation.CodegenBackendSession.BackendAssemblyResult;
import compiler.compilation.CodegenBackendSession.BackendTimings;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.ir.Ir.IrProgram;
import compiler.query.StoredBackendUnits;
import runtime.ValueText;
import std.bytes.Bytes;
import std.time.Clock;

/**
 * The Wasm backend of a compilation session (`wasm32`, `wasm-gc`). A build runs the Wasm backend on the final IR and nothing of
 * HashLink's; one whose pipeline inputs are the last build's takes that build's module whole (`reuse`). The session keeps the
 * bytes it built last, which tell whether a build changed the module, and the state of the live module a Wasm patch is checked
 * against (`patchBase`, `patch`). Both follow the candidate: a failed build leaves them as they were.
 *
 * A Wasm module is not patched into a running host, so a build has no revision history: each build is revision 1 of a fresh
 * module, as a plain HashLink build is. Unifying Wasm patch identities with HashLink's stable function ids is a later step.
 */
interface WasmCacheProvider extends BackendRegistry.BackendSessionCaches {
	var storedWasmUnits(default, null):StoredBackendUnits;
	var storedWasmManifest(default, null):StoredWasmManifest;
}

typedef WasmEmitter = (compiler.ir.Ir.IrProgram, compiler.backend.Backend.BackendOptions,
	Null<StoredBackendUnits>, ?compiler.core.SourceAnchor.SourceAnchors) -> compiler.backend.wasm.WasmCompilation;

/** Builds the modules of a live Wasm program (`WasmBackend`). */
interface WasmPatcher {
	function compilePatchBase(program:IrProgram, options:BackendOptions):WasmPatchArtifact;
	function compilePatch(previous:WasmPatchState, program:IrProgram, changed:Array<String>,
			options:BackendOptions):WasmPatchArtifact;
}

/**
 * The session names no emitter: the registry that makes it passes one, with the patcher of an emitter that patches, so that a
 * host links only the Wasm backends it passes (`Wasm32OnlyBackendRegistry`).
 */
class WasmBackendSession implements CodegenBackendSession {
	final emitter:WasmEmitter;
	final patcher:Null<WasmPatcher>;
	final target:BackendTarget;

	/** What `lowerIr` made of the last build's functions, shared with the candidates. */
	final loweredIr:WasmFunctionMemo;

	/** The module this session built last. */
	var lastBytes:Null<Bytes>;

	/** The live module's identities a replacement must keep (`WasmBackend.compilePatchBase`); null until a base is built. */
	public var patchState(default, null):Null<WasmPatchState>;

	public function new(target:BackendTarget, @:escaping emitter:WasmEmitter, ?patcher:WasmPatcher, ?lastBytes:Bytes,
			?patchState:WasmPatchState, ?loweredIr:WasmFunctionMemo) {
		this.target = target;
		this.emitter = emitter;
		this.patcher = patcher;
		this.lastBytes = lastBytes;
		this.patchState = patchState;
		this.loweredIr = loweredIr != null ? loweredIr : new WasmFunctionMemo();
	}

	public function backendTarget():BackendTarget
		return target;

	public function auditByAssembling(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			token:Null<CancellationToken>):Void
		assemble(context, ir, regenerated, token);

	/** The last build's module and the live patch state. */
	public function retainedStores():Array<BackendRetainedStore> {
		var bytes = lastBytes == null ? 0 : lastBytes.length;
		if (patchState != null)
			bytes += 1024;
		return [
			{
				name: "state.backend.wasm",
				entries: bytes > 0 ? 1 : 0,
				estimatedBytes: bytes,
				functions: 0
			}
		];
	}

	public function readsEveryFunction():Bool
		return true;

	public function forCandidate():BackendSession
		return new WasmBackendSession(target, emitter, patcher, lastBytes, patchState, loweredIr);

	/** The options a build runs the backend with: the request's (`Compiler.backendOptions`), or the defaults for the target. */
	public function options(context:CompilationContext):BackendOptions {
		var requested = context.backendOptions;
		if (requested != null) {
			if (requested.target != target)
				throw new InternalError('Wasm session for ${ValueText.of(target)} was given options for ${ValueText.of(requested.target)}');
			return requested;
		}
		return {
			target: target,
			debugNames: context.developmentMetadata,
			developmentMetadata: context.developmentMetadata,
			checkReuse: context.options.checkReuse,
			irCensus: context.options.irCensus
		};
	}

	public function environmentKey(context:CompilationContext):String {
		var opts = options(context);
		return "wasm:" + ValueText.of(opts.target)
			+ "|dn=" + (opts.debugNames ? "1" : "0")
			+ "|dm=" + (opts.developmentMetadata == true ? "1" : "0")
			+ "|im=" + (opts.importMemory == true ? "1" : "0")
			+ "|sm=" + (opts.sharedMemory == true ? "1" : "0")
			+ "|mb=" + (opts.memoryBase == null ? "" : ValueText.of(opts.memoryBase))
			+ "|mc=" + (opts.memoryContract == null ? "" : ValueText.of(opts.memoryContract))
			+ "|ms=" + (opts.wasmMemoryStats == true ? "1" : "0")
			+ "|ac=" + (opts.wasmGcAllocationCount == true ? "1" : "0")
			+ "|gs=" + (opts.wasmGcStress == true ? "1" : "0")
			+ "|rn=" + (opts.wasmRuntimeNeutral == true ? "1" : "0")
			+ "|le=" + (opts.wasmLegacyExceptions == true ? "1" : "0")
			+ "|hs=" + (opts.wasmHostStacks == true ? "1" : "0")
			+ "|cr=" + (opts.checkReuse == true ? "1" : "0")
			+ "|ic=" + (opts.irCensus == true ? "1" : "0")
			+ "|ex=" + (opts.exports == null ? "" : opts.exports.join(","))
			+ "|sl=" + (opts.standardLibrary ?? "")
			+ "|opt=" + context.options.key()
			+ "|src=" + (opts.sources != null ? context.sourcesKey() : "");
	}

	public function lowerIr(context:CompilationContext, ir:IrProgram):IrProgram {
		loweredIr.begin("", context.options.checkReuse);
		return WasmIrLowering.run(ir, loweredIr);
	}

	/** Whether the build's `@:noGc` functions are audited, as `IrNoGcAudit.audits` says of the pipeline's. */
	static function auditsNoGc(context:CompilationContext):Bool
		return !context.livePatching && context.options.inlining;

	public function assemble(context:CompilationContext, ir:IrProgram, regenerated:Array<String>,
			token:Null<CancellationToken>):BackendAssemblyResult {
		var allocationAtStart = AllocationMeter.sample();
		compiler.ir.analysis.IrReachability.IrReachabilityReport.report("final program", ir);
		var abiPlanningDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterAbi = AllocationMeter.sample();
		var opts = options(context);
		var session = context.session;
		var wasmCaches:Null<WasmCacheProvider> = session != null && session.backendCaches is WasmCacheProvider
			? cast session.backendCaches : null;
		var manifestStore = wasmCaches == null ? null : wasmCaches.storedWasmManifest;
		var manifestDigest = manifestStore != null ? WasmBuildManifest.computeDigest(ir, opts,
			opts.sources != null ? context.sourcesKey() : "", auditsNoGc(context)) : null;
		var previousManifest = manifestStore != null ? manifestStore.current() : null;
		var manifestHit = (previousManifest != null && manifestDigest != null
			&& previousManifest.matches(manifestDigest, ir.functions)) ? previousManifest : null;
		var last = lastBytes;
		if (manifestHit != null && !context.options.checkReuse) {
			var bytes = manifestHit.bytes();
			lastBytes = bytes;
			// Unchanged: the module is the bytes of the one this session built last.
			var unchanged = last != null && last.compare(bytes) == 0;
			var builtAt = Clock.unixTime() * 1000.0;
			if (token != null)
				token.check();
			return {
				artifact: new WasmArtifact(bytes),
				backendState: null,
				abi: null,
				reloadReasons: [],
				changedFunctions: [],
				requiresReload: false,
				unchanged: unchanged,
				baseRevision: 0,
				revision: 1,
				moduleFunctions: ir.functions.length,
				moduleNatives: ir.natives.length,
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
					AllocationMeter.delta("wasm-manifest-reuse", allocationAfterAbi, AllocationMeter.sample())
				]
			};
		}
		var compiled = emitter(ir, opts,
			{var wc: Null<WasmCacheProvider> = context.session != null
			&& context.session.backendCaches is WasmCacheProvider ? cast context.session.backendCaches : null;
		wc == null ? null : wc.storedWasmUnits;
		},
			auditsNoGc(context) ? context.sourceAnchors() : null),
			bytes = compiled.artifact.bytes;
		if (manifestHit != null && context.options.checkReuse) {
			var cachedBytes = manifestHit.bytes();
			if (cachedBytes.compare(bytes) != 0)
				throw new InternalError('--check-reuse: cached Wasm manifest output differs from fresh lowering (${cachedBytes.length} -> ${bytes.length} bytes)');
		}
		if (manifestStore != null && manifestDigest != null) {
			if (manifestHit != null)
				manifestStore.record(manifestHit);
			else
				manifestStore.record(new WasmBuildManifest(WasmBuildManifest.FORMAT, manifestDigest,
					ir.functions.copy(), ir.functions.length, bytes));
		}
		lastBytes = bytes;
		// Unchanged: the module is the bytes of the one this session built last.
		var unchanged = last != null && last.compare(bytes) == 0;
		var builtAt = Clock.unixTime() * 1000.0;
		if (token != null)
			token.check();
		return {
			artifact: new WasmArtifact(bytes),
			backendState: null,
			abi: null,
			reloadReasons: [],
			changedFunctions: [],
			requiresReload: false,
			unchanged: unchanged,
			baseRevision: 0,
			revision: 1,
			moduleFunctions: ir.functions.length,
			moduleNatives: ir.natives.length,
			linkedFunctions: compiled.reusedFunctions == null ? 0 : compiled.reusedFunctions,
			movedFunctions: 0,
			timings: noTimings,
			abiPlanningDoneAt: abiPlanningDoneAt,
			backendAssemblyDoneAt: builtAt,
			patchEncodingDoneAt: builtAt,
			assemblerCopyMs: 0.0,
			snapshotAttachmentMs: 0.0,
			allocationPhases: [
				AllocationMeter.delta("abi", allocationAtStart, allocationAfterAbi),
				AllocationMeter.delta("wasm-module", allocationAfterAbi, AllocationMeter.sample())
			]
		};
	}

	/** The last build's result for a build with its inputs: the module is the one this session built last, so it is unchanged. */
	public function reuse(previous:BackendAssemblyResult, at:Float):BackendAssemblyResult
		return {
			artifact: previous.artifact,
			backendState: null,
			abi: previous.abi,
			reloadReasons: previous.reloadReasons,
			changedFunctions: previous.changedFunctions,
			requiresReload: previous.requiresReload,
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

	public function difference(previous:BackendAssemblyResult, fresh:BackendAssemblyResult):Null<String> {
		var left = WasmArtifact.of(previous.artifact).bytes, right = WasmArtifact.of(fresh.artifact).bytes;
		if (left.compare(right) == 0)
			return null;
		return left.length != right.length
			? "module size " + left.length + " -> " + right.length : "module bytes differ";
	}

	/**
	 * Builds `program` as the base of a live Wasm module and keeps its patch state; `patch` checks replacements against it. The
	 * options are those of `options` with development metadata, as for every patch module.
	 */
	public function patchBase(program:IrProgram, options:BackendOptions):WasmPatchArtifact {
		var artifact = livePatcher().compilePatchBase(WasmIrLowering.run(program), options);
		patchState = artifact.state;
		return artifact;
	}

	/** A replacement for the functions in `changed`, checked against the live module's state, which it then becomes. */
	public function patch(program:IrProgram, changed:Array<String>, options:BackendOptions):WasmPatchArtifact {
		var state = patchState;
		if (state == null)
			throw new InternalError("A Wasm patch needs a live base module (patchBase)");
		var artifact = livePatcher().compilePatch(state, WasmIrLowering.run(program), changed, options);
		patchState = artifact.state;
		return artifact;
	}

	function livePatcher():WasmPatcher {
		var available = patcher;
		if (available == null)
			throw new InternalError("This Wasm session's backend does not patch a live module");
		return available;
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
	public function packLowered(scratch:compiler.core.Lz4Scratch):Void {}
	public function captureLivePositions(context:CompilationContext, cached:Array<compiler.ir.IrFunction>,
			ir:compiler.ir.Ir.IrProgram):Void {}
}
