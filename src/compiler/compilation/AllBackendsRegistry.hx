package compiler.compilation;

import compiler.abi.RuntimeAbi.RuntimeAbiDescriptor;
import compiler.backend.BackendTarget;
import compiler.backend.c.StoredHlcManifest;
import compiler.backend.hl.HlSectionWriter.HlSectionCache;
import compiler.backend.hl.incremental.HlFunctionQueries;
import compiler.backend.hl.incremental.HlModuleAssembler;
import compiler.backend.hl.persistence.HlAssemblerStateCodec;
import compiler.backend.hl.persistence.HlRuntimeIdentity;
import compiler.backend.wasm.WasmBackend;
import compiler.backend.wasm.incremental.StoredWasmManifest;
import compiler.compilation.BackendRegistry.BackendAbiBaseline;
import compiler.compilation.BackendRegistry.BackendBuildState;
import compiler.compilation.BackendRegistry.BackendSessionCaches;
import compiler.compilation.BackendRegistry.DecodedBackendSession;
import compiler.compilation.WasmBackendSession.WasmCacheProvider;
import compiler.ir.codec.IrBodyCodec;
import compiler.ir.codec.IrFunctionTable;
import compiler.ir.reuse.IrStageMemos;
import compiler.query.QueryDatabase;
import compiler.query.QueryKind.QueryCategory;
import compiler.query.StoredBackendUnits;
import compiler.query.WrittenQueryKind;
import std.bytes.Bytes;

/** Wraps a HashLink `RuntimeAbiDescriptor` behind the backend-neutral `BackendAbiBaseline` marker. */
class HlAbiBaseline implements BackendAbiBaseline {
	public final descriptor:RuntimeAbiDescriptor;

	public function new(descriptor:RuntimeAbiDescriptor)
		this.descriptor = descriptor;

	public static function wrap(descriptor:Null<RuntimeAbiDescriptor>):Null<BackendAbiBaseline>
		return descriptor == null ? null : new HlAbiBaseline(descriptor);

	public static function unwrap(baseline:Null<BackendAbiBaseline>):Null<RuntimeAbiDescriptor> {
		var wrapped:Null<HlAbiBaseline> = baseline == null ? null : baseline is HlAbiBaseline ? cast baseline : null;
		return wrapped == null ? null : wrapped.descriptor;
	}
}

/** Wraps a HashLink `HlModuleAssembler` behind the backend-neutral `BackendBuildState` marker. */
class HlBuildState implements BackendBuildState {
	public final assembler:HlModuleAssembler;

	public function new(assembler:HlModuleAssembler)
		this.assembler = assembler;

	public static function unwrap(state:Null<BackendBuildState>):Null<HlModuleAssembler> {
		var wrapped:Null<HlBuildState> = state == null ? null : state is HlBuildState ? cast state : null;
		return wrapped == null ? null : wrapped.assembler;
	}
}

/**
 * The function indices of the last HashLink build, by name, as linked (`HashLinkBackendSession`), with the sections they were linked
 * as: a write from those sections that links the same gives these indices again, the same object.
 */
typedef HlLinkedIndices = {
	final indices:Map<String, Int>;
	final sections:HlSectionCache;
}

/**
 * Query-database stores owned by the full compiler (`hl`, `hlc`, `wasm32`, `wasm-gc`).
 * Registers kinds in the exact historical order so existing query stores remain binary-compatible.
 */
class AllBackendSessionCaches implements WasmCacheProvider implements BackendSessionCaches {
	public var storedHlcUnits(default, null):StoredBackendUnits;
	public var storedHlcManifest(default, null):StoredHlcManifest;
	public var storedWasmUnits(default, null):StoredBackendUnits;
	public var storedWasmManifest(default, null):StoredWasmManifest;
	public var hlFunctions(default, null):HlFunctionQueries;
	final linkedIndices:WrittenQueryKind<HlLinkedIndices>;

	public var hlLinkedIndices(get, set):Null<HlLinkedIndices>;

	public function new(queries:QueryDatabase, stageMemos:IrStageMemos, functions:IrFunctionTable) {
		storedHlcUnits = queries.register(new StoredBackendUnits("hlc-units", true), Output);
		storedHlcManifest = queries.register(new StoredHlcManifest(functions), Output);
		storedWasmUnits = queries.register(new StoredBackendUnits("wasm-units", true), Output);
		storedWasmManifest = queries.register(new StoredWasmManifest(functions), Output);
		hlFunctions = new HlFunctionQueries(queries, stageMemos, stageMemos.table);
		linkedIndices = queries.register(new WrittenQueryKind<HlLinkedIndices>("session-hl-linked-indices", false,
			true), Output);
	}

	public function registerWarmCaches():Void {
		hlFunctions.registerWarmCaches();
	}

	public function clearWarmCaches():Void {
		hlFunctions.clearWarmCaches();
	}

	public function clear():Void {
		linkedIndices.clear();
	}

	public function forgetUnit(key:Int):Void {
		hlFunctions.natives.forget(key);
		hlFunctions.sharedCalls.forget(key);
		hlFunctions.fieldStores.forget(key);
	}

	inline function get_hlLinkedIndices():Null<HlLinkedIndices>
		return linkedIndices.value(0);

	inline function set_hlLinkedIndices(value:Null<HlLinkedIndices>):Null<HlLinkedIndices> {
		linkedIndices.write(0, value);
		return value;
	}

	public static function of(session:Null<SessionScope>):Null<AllBackendSessionCaches>
		return session == null || session.backendCaches == null
			? null : session.backendCaches is AllBackendSessionCaches ? cast session.backendCaches : null;
}

/** Full backend registry enabling `hl`, `hlc`, `wasm32`, `wasm64`, and `wasm-gc`. */
class AllBackendsRegistry implements BackendRegistry {
	public static final instance:BackendRegistry = new AllBackendsRegistry();

	function new() {}

	static function emitWasm(program:compiler.ir.Ir.IrProgram, options:compiler.backend.Backend.BackendOptions,
			unitCache:Null<StoredBackendUnits>,
			?noGcSources:compiler.core.SourceAnchor.SourceAnchors):compiler.backend.wasm.WasmCompilation
		return new WasmBackend().compileWithCache(program, options, unitCache, noGcSources);

	public function createSession(target:BackendTarget, ?identityState:Bytes):DecodedBackendSession {
		if (identityState == null)
			return {
				moduleId: HlRuntimeIdentity.createModuleId(),
				backend: new HashLinkBackendSession(new HlModuleAssembler()),
				publishedAbi: null,
				classIds: null,
				publicationTracking: false,
				acknowledgedRevision: 0,
				acknowledgedAbi: null,
				backendAvailable: false,
				compiledOnce: false,
				livePatching: false,
				rehydrationBaseline: null,
				typeState: null,
				specializationState: null
			};
		var identity = HlRuntimeIdentity.decodePersistent(identityState);
		var assemblerState = identity.assemblerState;
		var assembler = assemblerState == null
			? new HlModuleAssembler() : HlAssemblerStateCodec.decode(assemblerState);
		var rehydrationBaseline:Null<Map<String, Bytes>> = null;
		if (assemblerState != null) {
			var baseline:Map<String, Bytes> = [];
			rehydrationBaseline = baseline;
			for (sym => fn in assembler.cache.functions)
				baseline.set(sym.name(), IrBodyCodec.encode(fn));
		}
		return {
			moduleId: identity.moduleId,
			backend: new HashLinkBackendSession(assembler),
			publishedAbi: HlAbiBaseline.wrap(identity.publishedAbi),
			classIds: identity.classIds,
			publicationTracking: identity.publicationTracking,
			acknowledgedRevision: identity.acknowledgedRevision,
			acknowledgedAbi: HlAbiBaseline.wrap(identity.acknowledgedAbi),
			backendAvailable: assemblerState != null,
			compiledOnce: assemblerState != null,
			livePatching: true,
			rehydrationBaseline: rehydrationBaseline,
			typeState: identity.typeState,
			specializationState: identity.specializationState
		};
	}

	public function sessionForTarget(target:BackendTarget, current:BackendSession):BackendSession
		return switch target {
			case HashLink: new HashLinkBackendSession(new HlModuleAssembler());
			case HashLinkC: new CBackendSession();
			case Wasm32 | Wasm64 | WasmGc: new WasmBackendSession(target, emitWasm, new WasmBackend());
		};

	public function supportsTarget(target:BackendTarget):Bool
		return true;

	public function createSessionCaches(queries:QueryDatabase, stageMemos:IrStageMemos,
			functions:IrFunctionTable):Null<BackendSessionCaches>
		return new AllBackendSessionCaches(queries, stageMemos, functions);

	public function exportIdentityState(compiler:compiler.CompilerBase):Bytes {
		var persistence = compiler.publicationPersistence(),
			hashLink:Null<HashLinkBackendSession> = compiler.backend is HashLinkBackendSession
				? cast compiler.backend : null;
		// Live patching, and with it the identity a later session resumes, is HashLink's; another backend persists no layout.
		var assembler = hashLink == null ? null : hashLink.assembler,
			assemblerState = persistence.tracking && persistence.revision > 0
				&& assembler != null ? HlAssemblerStateCodec.encode(assembler) : null;
		return HlRuntimeIdentity.encodePersistent(compiler.moduleIdBytes(), compiler.state.types.exportState(),
			HlAbiBaseline.unwrap(compiler.state.publishedAbi), persistence.tracking, persistence.revision,
			HlAbiBaseline.unwrap(persistence.abi), assemblerState,
			compiler.state.genericSpecializations.exportState(), compiler.state.classIds);
	}
}
