package compiler.compilation;

import compiler.CompilerBase;
import compiler.core.AllocationMeter;
import compiler.core.InternalError;
import compiler.ffi.FfiRegistry;
import compiler.modules.ModuleGraph;
import compiler.modules.ModuleState;
import compiler.runtime.NativeRegistry;
import compiler.semantic.ModuleAnalyzer;
import std.bytes.Bytes;
import std.text.Format;
import std.time.Clock;

/**
 * One build: the state it works on (`state`, a copy of the compiler's that the compiler takes when the build succeeds), the
 * compiler's configuration as the build sees it, and the services the build derives from both (module graph, module analysis,
 * parse metering, target queries).
 */
class CompilationContext {
	/** What the build owns and changes; the compiler's own state stays as it was until it adopts this one. */
	public final state:SessionState;

	/**
	 * What the session keeps for its next build (`SessionScope`), or null when the compile keeps none (`CompileOptions.keepSession`
	 * off): the one test of whether a build keeps a session. A build without one writes no memo a next build would read, so it has
	 * none to release; what it keeps of its own build data for later phases, `retention` lets go as early as it can. A build
	 * that keeps one only to fill a unit cache ends it halfway (`endSession`).
	 */
	public var session(default, null):Null<SessionScope>;

	/** Parsing, dependency loading and import resolution over `state.modules`. */
	public final moduleAnalyzer:ModuleAnalyzer;

	/** The module graph this build resolves; it starts empty. */
	public final graph = new ModuleGraph();

	/** Modules compiled with every entry (Compiler.addRootModule): every body of one is typed. */
	public final rootModules:Array<String>;

	/**
	 * The modules typing can call into although no source names them (`RuntimeType.programModules`): in the graph from the start,
	 * each body typed when the program reaches it, as a library's is.
	 */
	public final runtimeModules:Array<String> = [];

	public final moduleId:Bytes;
	public final natives:NativeRegistry;
	public final ffi:FfiRegistry;

	/** How the backend assembles: see the fields of the same names on `Compiler`. */
	public final livePatching:Bool;

	/** Immutable descriptor of the build target's profile, value lanes, pointer width, and pipeline capabilities. */
	public final capabilities:compiler.ir.pipeline.TargetCapabilities;

	/** `Compiler.analysisOnly`: the frontend makes no IR objects. */
	public final analysisOnly:Bool;

	/** `AnalysisRequest.bodyLoading`; set by the analysis that asked. Every other build loads everything. */
	public var bodyLoading:BodyLoading = Full;

	/** A non-indexing build or strict check can retry with full syntax on a late body request. */
	public var allowRestoredHeaders = false;

	/** Restored modules needed only for declaration lookup after the demand walk. */
	public var restoredHeaders:Null<Map<String, Bool>>;

	/** Modules a prior `DemandBodiesNeeded` retry proved require full syntax bodies. */
	public var fullBodyModules:Null<Map<String, Bool>> = null;

	/** `AnalysisRequest.tolerateUnresolved`: tolerate missing modules and unknown types or variables as `Dynamic`. */
	public final tolerateUnresolved:Bool;

	/** `AnalysisRequest.keepsFailedBodies`. */
	public final keepsFailedBodies:Bool;

	/** `AnalysisRequest.repairsSyntax`: type a module that does not parse as the parser repairs it. */
	public final repairsSyntax:Bool;

	/**
	 * `AnalysisRequest.readsBodies`: the bodies of `indexedBodyModules` a store released are typed again, and a failed typing keeps
	 * what it typed of the failed bodies, without semantic models.
	 */
	public final readsBodies:Bool;

	/** `AnalysisRequest.indexedBodyModules`: modules whose typed bodies are indexed, or null for all. */
	public final indexedBodyModules:Null<Map<String, Bool>>;

	public final developmentMetadata:Bool;

	/** See `Compiler.nativeDebugInfo`. */
	public final nativeDebugInfo:Bool;

	/** See `Compiler.meterPasses`. */
	public final meterPasses:Bool;

	/** See `Compiler.cDirectory`. */
	public final cDirectory:Null<String>;

	/** See `Compiler.releaseSyntaxAfterTyping` and `BuildRetentionPolicy`. */
	public final releaseSyntaxAfterTyping:Bool;

	/**
	 * Retention and memory-release policy for this build's default `(lowers, buildSemanticModels)` flags.
	 * Use `retentionPolicy(lowerToIr, indexSemantics)` when a frontend pass overrides `lowerToIr` or `indexSemantics`.
	 */
	public var retention(default, null):BuildRetentionPolicy;

	/** See `Compiler.savesUnitsAfterTables`. */
	public final savesUnitsAfterTables:Null<(SessionState) -> Void>;

	/** See `Compiler.eagerUnitLowering`. */
	public final eagerUnitLowering:Bool;

	/**
	 * Restored deferred units that a prior `DemandBodiesNeeded` retry proved are now reached and must be retyped instead of
	 * restored header-only (`CompilationTransaction.run`, `StoredModules.restore`).
	 */
	public var forceDemandUnits:Null<Map<String, Bool>> = null;

	/**
	 * Whether the declarations are typed again rather than taken with the static fields a store restored without their
	 * initializers: a retry sets it when a boot function is to be made again from one (`StaticInitializersNeeded`).
	 */
	public var typesStaticInitializers:Bool = false;

	public final backendOptions:Null<compiler.backend.Backend.BackendOptions>;

	/** The passes and self-checks this compile runs (`CompileOptions`). */
	public final options:compiler.CompileOptions;

	/** The reserved field slots of a live build's objects (`Compiler.liveFieldReserve`). */
	public final liveFieldReserve:Int;

	/**
	 * Whether the program must have its executable entry point. A build always needs it; an analysis needs it only when it stands
	 * for a build (`--no-output`), not when the editor types a library.
	 */
	public final requireEntry:Bool;

	/**
	 * Whether what the frontend types is lowered, by this build or by its caller (`Frontend`), so it types what lowering calls
	 * as well (`DemandedBodies`). An analysis for the editor or a check lowers nothing.
	 */
	public final lowers:Bool;

	/** The functions the frontend typed: those an edit invalidated, or every one in a first build. */
	public var frontendTypedFunctions = 0;

	/** Where the frontend's stages spent their time and allocation (see `FrontendCompilation.stagesReport`). */
	public var frontendStages:Null<compiler.compilation.FrontendCompilation.FrontendStages> = null;

	/** What each IR pass allocated in this compile, in the order the passes first ran (`IrPassMeter`). */
	public final irPassCosts:Array<compiler.core.IrPassMeter.IrPassCost> = [];

	/** Time and allocation of every `parse` so far; a pass reports the difference, since parsing happens in the graph and in semantic assembly. */
	public var parseMs = 0.0;

	public var parseBytes = 0.0;
	public var parseCount = 0.0;

	/** How many modules were parsed so far: a restarted build that changed nothing parses none, once outlines are stored. */
	public var modulesParsed = 0;

	/** How many times the compile started again before this attempt because a body the parse skipped was needed. */
	public var bodyRestarts = 0;

	/** How many times the compile started again before this attempt to type demanded bodies (`DemandBodiesNeeded`). */
	public var demandRestarts = 0;

	/** The functions this build exports in place of the compiler's own (`Compiler.setExportedFunctions`), or null. */
	public var exportsInstead:Null<Array<String>> = null;

	/** Whether the functions this build lowers keep their typed bodies, which the session it was copied from still holds. */
	public var keepsTypedBodies = false;

	final owner:CompilerBase;
	final defines:Map<String, String>;
	final buildSemanticModels:Bool;

	public function new(compiler:CompilerBase, state:SessionState, buildSemanticModels = true, requireEntry = false,
			lowers = true, tolerateUnresolved = false, ?indexedBodyModules:Map<String, Bool>,
			repairsSyntax = false, readsBodies = false, keepsFailedBodies = false, ?options:compiler.CompileOptions) {
		this.keepsFailedBodies = keepsFailedBodies ?? false;
		this.readsBodies = readsBodies ?? false;
		var buildSemanticModels = buildSemanticModels ?? true;
		var requireEntry = requireEntry ?? false;
		var lowers = lowers ?? true;
		var tolerateUnresolved = tolerateUnresolved ?? false;
		var repairsSyntax = repairsSyntax ?? false;
		this.owner = compiler;
		this.requireEntry = requireEntry;
		this.lowers = lowers;
		this.buildSemanticModels = buildSemanticModels;
		this.state = state;
		session = owner.options.keepSession ? state.sessionScope : null;
		defines = owner.defines;
		rootModules = owner.rootModules.copy();
		moduleId = owner.moduleId;
		natives = owner.natives;
		ffi = owner.ffi;
		livePatching = owner.livePatching;
		capabilities = owner.targetCapabilities();
		analysisOnly = owner.analysisOnly;
		this.tolerateUnresolved = tolerateUnresolved;
		this.repairsSyntax = repairsSyntax;
		this.indexedBodyModules = indexedBodyModules;
		developmentMetadata = owner.developmentMetadata;
		nativeDebugInfo = owner.nativeDebugInfo;
		meterPasses = owner.meterPasses;
		cDirectory = owner.cDirectory;
		releaseSyntaxAfterTyping = owner.releaseSyntaxAfterTyping;
		backendOptions = owner.backendOptions;
		savesUnitsAfterTables = owner.savesUnitsAfterTables;
		eagerUnitLowering = owner.eagerUnitLowering;
		var options:compiler.CompileOptions = options ?? owner.options;
		this.options = options;
		liveFieldReserve = owner.liveFieldReserve;
		// A copy: the loader remembers the names no root holds, and each build probes again for those.
		// Only builds that construct semantic models (IDE/language service) read retained token tables after parsing.
		moduleAnalyzer = new ModuleAnalyzer(state.modules, state.types, natives, defines,
			owner.backendTarget, owner.sourceLoader.copy(), buildSemanticModels,
			state.declarationOwners, buildSemanticModels, options.scriptModule, options, ffi, session);
		moduleAnalyzer.repairsSyntax = repairsSyntax;
		moduleAnalyzer.prefetchesSymbols = analysisOnly;
		retention = BuildRetentionPolicy.of(this, lowers, buildSemanticModels);
	}

	/**
	 * Retention and memory-release policy for a frontend pass with explicit `lowerToIr` and `indexSemantics` flags.
	 * Reuses `retention` when they match this context's defaults.
	 */
	public function retentionPolicy(lowerToIr:Bool, indexSemantics:Bool):BuildRetentionPolicy
		return (lowerToIr == lowers
			&& indexSemantics == buildSemanticModels) ? retention : BuildRetentionPolicy.of(this, lowerToIr,
			indexSemantics);

	/**
	 * Ends the session of a build no later one follows (`Compiler.savesUnitsAfterTables`): from here on the build is one that keeps
	 * none, and lets go of its data as such a build does.
	 */
	public function endSession():Void {
		if (session == null)
			return;
		state.endSession();
		session = null;
		retention = BuildRetentionPolicy.of(this, lowers, buildSemanticModels);
	}

	/** Whether the build keeps its final IR for its caller: every one with a session, unless it ended (`CompileOptions.keepIr`). */
	public function keepsIr():Bool
		return options.keepIr && (session != null || !options.keepSession);

	/**
	 * Ends phase `name` (`PhaseCollections`): a build whose session ends halfway collects as one that keeps none does.
	 * `holdsPeak` says whether such a build's memory peak depends on a collection there.
	 */
	public function endPhase(name:String, holdsPeak:Bool = true):Void
		compiler.core.PhaseCollections.end(name, options.phaseCollections || savesUnitsAfterTables != null,
			options.keepSession, state.buildsMostOfProgram(), holdsPeak);

	/** A context with this one's configuration over `state`. */
	public function over(state:SessionState):CompilationContext
		return new CompilationContext(owner, state, buildSemanticModels, requireEntry, lowers, tolerateUnresolved,
			indexedBodyModules, repairsSyntax, readsBodies, keepsFailedBodies);

	public function parse(module:ModuleState, headerOnly:Bool = false):Void {
		var startedAt = Clock.unixTime() * 1000.0, before = AllocationMeter.sample();
		moduleAnalyzer.parse(module, headerOnly);
		var after = AllocationMeter.sample();
		parseMs += Clock.unixTime() * 1000.0 - startedAt;
		parseBytes += after.bytes - before.bytes;
		parseCount += after.count - before.count;
		modulesParsed++;
	}

	public function identitySalt():String
		return owner.identitySalt();

	public function nativeLayoutTarget():String
		return owner.nativeLayoutTarget();

	public function isWasmTarget():Bool
		return capabilities.isWasm;

	/** Whether this live-patching build can be handed another load's objects (live HashLink sessions). */
	public inline function retainsLiveObjects():Bool
		return livePatching && capabilities.retainsLiveObjects;

	/**
	 * The build's sources, which place the anchors IR locations count from (`SourceAnchors`), with what `history` remembers; with
	 * `previous`, the last build's placements over the same history, taken for the anchors of the files whose text is the same
	 * (checked under `--check-reuse`).
	 */
	public function sourceAnchors(?history:compiler.core.SourceAnchor.SourceAnchorHistory,
			?previous:compiler.core.SourceAnchor.SourceAnchors):compiler.core.SourceAnchor.SourceAnchors
		return new compiler.core.SourceAnchor.SourceAnchors([for (module in state.modules)
			module.source.path => module.source],
			history, previous, options.checkReuse);

	/**
	 * What `sourceAnchors` places anchors from, as a short text: the same for the same texts at the same paths, of every module or of
	 * those at `paths`. Two independent 32-bit sums, so the modules' order does not matter and nothing is sorted or allocated per
	 * module.
	 */
	public function sourcesKey(?paths:Map<String, Bool>):String {
		var first = 0, second = 0, count = 0;
		for (module in state.modules) {
			var source = module.source, pathHash = source.pathHash;
			if (paths != null && !paths.exists(source.path))
				continue;
			first += mix(pathHash ^ source.contentHash());
			second += mix(pathHash + source.secondContentHash() * 31);
			count++;
		}
		return count + ":" + Format.hex(first, 8).toUpperCase() + Format.hex(second, 8).toUpperCase();
	}

	/** Spreads every bit of `value` over the result (a 32-bit finalizer), so sums of mixed values rarely collide. */
	static function mix(value:Int):Int {
		value = (value ^ (value >>> 16)) * 0x7FEB352D;
		value = (value ^ (value >>> 15)) * (cast 0x846CA68B:Int);
		return value ^ (value >>> 16);
	}

	/**
	 * Whether the build describes its runtime ABI (`RuntimeAbi`): a live build plans against it, a kept session plans its next build
	 * with it, and a Wasm build records it in its state. A plain HashLink build that keeps no session has no reader for it.
	 */
	public function describesRuntimeAbi():Bool
		return livePatching || isWasmTarget();

	public function targetProfile():compiler.ir.pipeline.TargetProfile
		return capabilities.profile;

	public function valueArrayTarget():compiler.ir.passes.values.IrValueLaneLayout.IrValueLaneTarget
		return capabilities.lanes();

	public function exportedFunctions():Array<String>
		return rawExportedFunctions().copy();

	@:allow(compiler.compilation)
	inline function rawDefines():Map<String, String>
		return defines;

	@:allow(compiler.compilation)
	inline function rawExportedFunctions():Array<String>
		return exportsInstead ?? owner.exportedFunctions;

	/**
	 * The functions an instrumented build probes, or null for an ordinary build. `haxeon-instrument=1` turns
	 * instrumentation on; `haxeon-instrument-include` and `haxeon-instrument-exclude` hold comma-separated patterns.
	 */
	public function instrumentScope():Null<compiler.ir.inspect.IrInstrumentation.IrInstrumentationScope> {
		var option = defines.get("haxeon-instrument");
		if (option == null || option == "0")
			return null;
		if (option != "1")
			throw new InternalError("haxeon-instrument must be 0 or 1");
		return new compiler.ir.inspect.IrInstrumentation.IrInstrumentationScope(compiler.ir
			.inspect.IrInstrumentation.IrInstrumentationScope.patterns(defines.get("haxeon-instrument-include")),
			compiler.ir.inspect.IrInstrumentation.IrInstrumentationScope
			.patterns(defines.get("haxeon-instrument-exclude")));
	}

	/** The compile-time defines, as one comparable text (they select targets, inlining and instrumentation). */
	public function definesKey():String {
		var names = [for (name in defines.keys()) name];
		std.Comparison.sort(names);
		return [for (name in names) name + "=" + defines.get(name)].join("\n");
	}

	public static function mapIsEmpty(values:Map<String, Bool>):Bool {
		for (_ in values.keys())
			return false;
		return true;
	}
}
