package compiler.compilation;

import compiler.core.HostEnv;
import compiler.core.AllocationMeter;
import compiler.core.AllocationMeter.AllocationSnapshot;
import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.core.CancellationToken;
import compiler.core.InternalError;
import compiler.core.PeakProbe;
import compiler.ir.gen.IrGenerator;
import compiler.ir.Ir.IrCNative;
import compiler.ir.Ir.IrEnum;
import compiler.ir.Ir.IrInterface;
import compiler.ir.Ir.IrNative;
import compiler.ir.Ir.IrObject;
import compiler.ir.Ir.IrProgram;
import compiler.ir.Ir.IrStaticField;
import compiler.ir.Ir.IrType;
import compiler.ir.IrFunction;
import compiler.ir.IrTypeIds;
import compiler.ir.inspect.IrInstrumentation.IrInstrumentationScope;
import compiler.modules.ModuleState;
import compiler.modules.ModuleUnits.UnitVersion;
import compiler.semantic.SemanticAssembly;
import compiler.semantic.SemanticAssembly.SemanticAssemblyResult;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.Typer.TyperPhaseMetrics;
import std.time.Clock;

/**
 * Where one frontend pass spent its time and allocation, by stage, and the parsing done inside it (it happens in the graph and in
 * semantic assembly, so it is kept apart rather than as a stage). Kept as numbers: the line `report` makes is written only when a
 * report prints it, so a build allocates the same whatever the clock reads.
 */
typedef FrontendStages = {
	final stages:Array<{name:String, ms:Float, allocation:PhaseAllocation}>;
	final parseMs:Float;
	final parseBytes:Float;
	final parseCount:Float;
}

typedef FrontendResult = {
	final ir:Null<IrProgram>;
	final moduleNames:Array<String>;
	/**
	 * Null when a compile that keeps no session (`CompileOptions.keepSession`) has released it: once the IR tables are assembled
	 * from it, or before the backend.
	 */
	var typedProgram:Null<TypedProgram>;

	/** Immutable facts derived from `typedProgram`, committed alongside `lastTypedProgram`. */
	final programFacts:compiler.ir.pipeline.ProgramFacts;

	/** The typed program's native type descriptors, which outlive it. */
	final nativeTypeDescriptors:Array<compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData>;

	/** The bodies typed for their errors alone, in a build that indexes semantics (`FrontendBuild.checkedBodies`). */
	final checkedBodies:Array<compiler.types.typing.TypingMetrics.CheckedBody>;

	/** What the bodies failed with, in an editor's analysis that keeps the program (`FrontendBuild.failure`). */
	final failure:Null<compiler.types.typing.TypingFailure>;

	final retyped:Array<String>;
	final invalidations:Array<compiler.semantic.Invalidation.InvalidatedArtifact>;
	final regenerated:Array<String>;

	final typerMetrics:TyperPhaseMetrics;
	final frontendGraphDoneAt:Float;
	final semanticAliasMs:Float;
	final semanticCanonicalizationMs:Float;
	final semanticContributionReuseMs:Float;
	final semanticContributionRebuildMs:Float;
	final semanticInvalidationMs:Float;
	final semanticAllocatedBytes:Float;
	final scannedBodies:Int;
	final graphParseMs:Float;
	final graphDependencyMs:Float;
	final graphInitializationMs:Float;
	final frontendTypedFunctions:Int;
	final frontendStages:Null<FrontendStages>;
	final irPassCosts:Array<compiler.core.IrPassMeter.IrPassCost>;
	final frontendDoneAt:Float;

	/** Semantic analysis of the final frontend pass, which `typingLoweringDoneAt - frontendDoneAt` includes. */
	final analysisMs:Float;

	/** Typed AST to IR generation of the final frontend pass, which `typingLoweringDoneAt - frontendDoneAt` includes. */
	final irGenerationMs:Float;

	final typingLoweringDoneAt:Float;
	final irAssemblyDoneAt:Float;
	final allocationPhases:Array<PhaseAllocation>;

	/** The earlier build whose final IR this one equals, when every input of the IR pipeline matched (see `PipelineSnapshot`). */
	final reused:Null<PipelineSnapshot>;

	/** Why no earlier build could be reused, when there was one to compare with; null otherwise. */
	final reuseMiss:Null<String>;
}

/** A unit a build deferred for the reachability walk, with the IR the last build had of it. */
typedef DemandChangedUnit = {
	module:String,
	fn:compiler.types.TypedAst.TypedFunction,
	previous:Null<IrFunction>,
	generated:Bool
}

/**
 * One frontend build: its inputs, what its phases hand to each other, and the time and allocation readings taken at the phase
 * boundaries. `FrontendCompilation.run` makes one per compile.
 */
class FrontendBuild {
	static final EMPTY_ALLOCATION:AllocationSnapshot = {
		bytes: 0.0,
		count: 0.0,
		collections: 0.0,
		markMicros: 0.0
	};
	static final EMPTY_TYPER_METRICS:TyperPhaseMetrics = {
		allocationPhases: [],
		declarationMs: 0.0,
		shapeConnectionMs: 0.0,
		signatureTypingMs: 0.0,
		setupMs: 0.0,
		noReturnMs: 0.0,
		metadataMs: 0.0,
		classBodiesMs: 0.0,
		functionBodiesMs: 0.0,
		generatedMs: 0.0,
		bodyTransitionMs: 0.0,
		assemblyMs: 0.0,
		finalizationMs: 0.0
	};

	public final context:CompilationContext;
	public final entryModule:String;
	public final token:Null<CancellationToken>;
	public final rollbackModules:Map<String, ModuleState>;
	public final lowerToIr:Bool;
	public final indexSemantics:Bool;

	// The start of the pass.
	public var allocationAtStart:AllocationSnapshot = EMPTY_ALLOCATION;
	public var passStartedAt:Float = 0.0;
	public var parseMsAtStart:Float = 0.0;
	public var parseBytesAtStart:Float = 0.0;
	public var parseCountAtStart:Float = 0.0;

	// The module graph.
	public var names:Array<String> = [];
	public var initializationClasses:Array<String> = [];
	public var graphParseMs = 0.0;
	public var graphDependencyMs = 0.0;
	public var graphInitializationMs = 0.0;
	public var frontendGraphDoneAt:Float = 0.0;
	public var allocationAfterGraph:AllocationSnapshot = EMPTY_ALLOCATION;

	// Semantic assembly.
	public var semanticAssembly(get, set):SemanticAssemblyResult;
	var _semanticAssembly:Null<SemanticAssemblyResult> = null;
	public var frontendDoneAt:Float = 0.0;
	public var allocationAfterSemantic:AllocationSnapshot = EMPTY_ALLOCATION;

	// Signature inference and typing.
	public var allocationAfterAnalysis:AllocationSnapshot = EMPTY_ALLOCATION;
	public var analysisDoneAt:Float = 0.0;

	/**
	 * Whether declarations may be kept from the last typing (`FrontendTypingPhase.typeProgram`): always by a build or a check,
	 * and by an editor's analysis only when the last one had no unknown name in a declaration.
	 */
	public var keepsDeclarations = false;
	public var typingDoneAt:Float = 0.0;
	public var allocationAfterProgramTyping:AllocationSnapshot = EMPTY_ALLOCATION;
	/** Null once released (`FrontendCompilation.throughTables`); its native type descriptors are kept below. */
	public var typedNew:Null<TypedProgram>;

	/** The typed program, which the phases up to the IR tables read; an error once it is released. */
	public function typed():TypedProgram {
		var program = typedNew;
		if (program == null)
			throw new InternalError("The typed program was read after it was released");
		return program;
	}

	public var nativeTypeDescriptors:Array<compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData> = [];
	public var typerMetrics:TyperPhaseMetrics = EMPTY_TYPER_METRICS;
	public var generator(get, set):IrGenerator;
	var _generator:Null<IrGenerator> = null;
	public var runtimeDependencies:Array<{
		var functionName:String;
		var target:String;
	}> = [];
	public var openedStructures:Map<String, Map<String, Bool>> = [];
	public var enumSpecializations:Map<String, Map<String, Bool>> = [];

	/**
	 * Whether a fact lowering reads changed since this state's last build (`LoweringFacts`): the typing and lowering phases then
	 * scan the units they keep for IR made over a changed fact (`LoweringFacts.staleIr`). Everything else made over the
	 * facts (objects, printers, boot functions) reads them in the session's database.
	 */
	public var loweringFactsChanged = false;
	public var typedUnits:Map<String, Bool> = [];

	/** The structures each unit met in this build's typing, which its module keeps (`publishStructures`). */
	public var anonymousUnits:Map<String, Array<compiler.types.TypedAst.TypedAnonymous>> = [];

	/** The lint facts this build's typing recorded, by unit, in a build that keeps a session (`publishLintFacts`). */
	public var lintUnits:Map<String, Array<compiler.types.TypedAst.LintFact>> = [];

	/**
	 * The structures only units this build did not type met, which the program has while one of them stays (`publishKeptStructures`),
	 * ordered by name.
	 */
	public var keptStructures:Array<compiler.types.TypedAst.TypedAnonymous> = [];

	/** The signatures of the unannotated functions this build typed, by key, which `publishInferredSignatures` keeps. */
	public var inferredSignatures:Map<String, compiler.types.DeclarationTypes.InferredSignature> = [];

	/** What the units typed in this build read (`DeclarationReads`), which `publishUnitReads` keeps in their modules. */
	public var reads:Null<compiler.semantic.DeclarationReads>;

	/**
	 * The bodies this build typed for their errors alone (`TypingMetrics.CheckedBody`), kept in a build that indexes semantics:
	 * `publishIndex` indexes them in their modules.
	 */
	public var checkedBodies:Array<compiler.types.typing.TypingMetrics.CheckedBody> = [];

	/** What the bodies of an editor's analysis failed with, when it keeps the program all the same (`FailedBodies`). */
	public var failure:Null<compiler.types.typing.TypingFailure> = null;

	// Publication of the typed program, pruning and IR generation.

	/** What this build changed since the last one, as the phases after semantic assembly read it. */
	public var delta(get, never):CompilationDelta;

	var _delta:Null<CompilationDelta> = null;

	public var reindexedModules:Map<String, Bool> = [];
	public var allocationAfterIndexRebuild:AllocationSnapshot = EMPTY_ALLOCATION;
	public var retyped:Array<String> = [];
	public var regenerated:Array<String> = [];

	/** The functions this build lowered to IR, whose typed bodies it lets go once its IR is assembled (`releaseTypedBodies`). */
	public final releasedBodies:Array<compiler.types.TypedAst.TypedFunction> = [];

	public var currentSpecializedOwners:Map<String, Bool> = [];

	/** The members of `currentSpecializedOwners` that wait for code to reach them, as the prune found them (`ProgramUnits`). */
	public var memberDemands:Null<compiler.types.typing.SpecializationMembers.MemberDemands> = null;

	/**
	 * The objects of the classes and structures of the typed program (`publishObjects`), and of the structures only kept units met
	 * (`publishKeptStructures`).
	 */
	public var declaredObjects:Array<IrObject> = [];

	/** What this build's objects are made under (`publishObjects`), or null in a build that makes none. */
	public var objectInputs:Null<ObjectInputs> = null;

	/** The objects this build's typing made for closures, by name, which `publishFunctions` keeps with the functions that made them. */
	public var closureObjects:Null<Map<String, IrObject>> = null;

	/** The value objects' layouts on the canonical ABI, by name, which the inline enum lowering reads (`publishObjects`). */
	public var canonicalObjects:Map<String, IrObject> = [];
	public var allocationAfterObjects:AllocationSnapshot = EMPTY_ALLOCATION;
	public var typedByName:Map<String, compiler.types.TypedAst.TypedFunction> = [];

	/**
	 * Function owners resolved during publication or pruning, kept separate from `semanticAssembly.owners` so adding generated
	 * or kept owners does not resize the program-wide canonical owner map.
	 */
	public var extraOwners:Null<Map<String, String>> = null;

	/**
	 * Post-prune `PruneLedger` when `keepsPrune` deferred copying kept generated function owners into `extraOwners`.
	 * Read lazily by `ownerOf` only if a post-prune phase actually asks for a kept generated function's owner.
	 */
	public var keptPruneLedger:Null<PruneLedger> = null;

	public var keptPruneOwners:Null<Map<String, String>> = null;

	public function ownerOf(name:String):Null<String> {
		var existing = semanticAssembly.owners.get(name);
		if (existing != null)
			return existing;
		var extra = extraOwners;
		if (extra != null) {
			var found = extra.get(name);
			if (found != null)
				return found;
		}
		var ledger = keptPruneLedger;
		if (ledger == null)
			return null;
		var kept = keptPruneOwners;
		if (kept == null) {
			kept = ledger.keptOwners(semanticAssembly.owners, extra);
			keptPruneOwners = kept;
		}
		return kept.get(name);
	}

	public inline function recordExtraOwner(name:String, module:String):Void {
		var extra = extraOwners;
		if (extra == null) {
			extra = [];
			extraOwners = extra;
		}
		extra.set(name, module);
	}
	public var touchedModules:Map<String, Bool> = [];

	/** The unannotated declarations this build typed with another type than the build before published. */
	public final changedDeclarations:Array<{declaration:String, before:String, after:String}> = [];

	public var allocationAfterFunctions:AllocationSnapshot = EMPTY_ALLOCATION;
	public var allocationAfterIndexPublication:AllocationSnapshot = EMPTY_ALLOCATION;
	public var allocationBeforeModulePrune:AllocationSnapshot = EMPTY_ALLOCATION;
	public var allocationAfterModulePrune:AllocationSnapshot = EMPTY_ALLOCATION;
	public var allocationAfterPrune:AllocationSnapshot = EMPTY_ALLOCATION;
	public var irGenerationDoneAt:Float = 0.0;
	public var typingLoweringDoneAt:Float = 0.0;
	public var allocationAfterTyping:AllocationSnapshot = EMPTY_ALLOCATION;
	public var allocationPhases:Array<PhaseAllocation> = [];

	// The input of the IR pipeline.
	public var cachedNames:Array<String> = [];
	public var cached:Array<IrFunction> = [];
	public var irNatives:Array<IrNative> = [];
	public var irCNatives:Array<IrCNative> = [];
	public var instrumentScope:Null<IrInstrumentationScope>;
	public var objects:Array<IrObject> = [];
	public var interfaces:Array<IrInterface> = [];
	public var enums:Array<IrEnum> = [];
	public var staticFields:Array<IrStaticField> = [];
	public var initializers:Array<IrFunction> = [];
	public var reflectable:Array<String> = [];

	// On-demand IR generation (`IrDemandWalk`).
	public var tablesPrepared = false;
	public var liveInitializers:Array<IrFunction> = [];
	public var staticInitProbes:Null<compiler.core.Symbol.SymbolMap<IrFunction>> = null;
	public var demandReached:Null<compiler.core.Symbol.SymbolMap<Bool>> = null;
	public var demandStubs:Array<IrFunction> = [];
	public var demandSortedNames:Null<Array<String>> = null;
	public var demandStubsByName:Null<Map<String, IrFunction>> = null;
	public var demandLowered = 0;
	public var demandSkipped = 0;
	public var demandSkippedIds:Null<compiler.core.Symbol.SymbolMap<Bool>> = null;
	public var demandPrunedAny = false;
	public var demandChangedUnits:Array<DemandChangedUnit> = [];
	public var demandPreviousIr:Map<String, IrFunction> = [];
	/** The shared helpers this build published as typed anew, which alone count as typed again when they had no IR before. */
	public var newlyTypedHelpers:Map<String, Bool> = [];
	public var unreachedRuntimeFlags = 0;
	public var unreachedFastPaths:Array<String> = [];

	// The IR pipeline and what it changed.
	public var ir(get, set):IrProgram;
	var _ir:Null<IrProgram> = null;
	public var inlinerChanged:Array<String> = [];
	public var reusedPipeline:Null<PipelineSnapshot>;
	public var reuseMiss:Null<String>;
	public var matchesPrevious:Bool = false;
	public var checkingReuse:Bool = false;

	public function new(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>, lowerToIr:Bool, indexSemantics:Bool) {
		this.context = context;
		this.entryModule = entryModule;
		this.token = token;
		this.rollbackModules = rollbackModules;
		this.lowerToIr = lowerToIr;
		this.indexSemantics = indexSemantics;
	}

	function get_semanticAssembly():SemanticAssemblyResult {
		var value = _semanticAssembly;
		if (value == null)
			throw new InternalError("semanticAssembly was read before semantic assembly");
		return value;
	}

	function set_semanticAssembly(value:SemanticAssemblyResult):SemanticAssemblyResult
		return _semanticAssembly = value;

	function get_delta():CompilationDelta {
		var value = _delta;
		if (value == null) {
			var assembly = semanticAssembly;
			_delta = value = new CompilationDelta(assembly.wholeReach == null
				&& assembly.declarationsFollowedAgain.length == 0);
		}
		return value;
	}

	function get_generator():IrGenerator {
		var value = _generator;
		if (value == null)
			throw new InternalError("generator was read before typing");
		return value;
	}

	function set_generator(value:IrGenerator):IrGenerator
		return _generator = value;

	function get_ir():IrProgram {
		var value = _ir;
		if (value == null)
			throw new InternalError("ir was read before IR assembly");
		return value;
	}

	function set_ir(value:IrProgram):IrProgram
		return _ir = value;

	/**
	 * The module a shared helper whose origin is `origin` is emitted into: the module declaring its subject
	 * (`HelperRequests.subjectOrigin`), or for a helper of a type no declaration owns the shared helper module (`SharedHelperModule`),
	 * which every build has, whatever its entry and roots. Null when `origin` is no subject's. Which code, entry or analysis asked
	 * for the helper, or asked first, has no part in it (docs/design/HELPER_OWNERSHIP.md).
	 */
	public function subjectModule(origin:String):Null<String> {
		var subject = compiler.types.typing.HelperRequests.originSubject(origin);
		if (subject == null)
			return null;
		if (subject == "")
			return compiler.modules.SharedHelperModule.NAME;
		var module = context.state.declarationOwners.get(subject);
		if (module == null)
			throw new compiler.core.InternalError('No source module declares "$subject", the subject of a shared helper');
		return module;
	}
}

/** What a previous IR function names that `FrontendTypingPhase.retainedFromPrevious` may retain: classes and enums, each once. */
typedef TypeMentions = {
	final classes:Array<String>;
	final enums:Array<String>;
}

/** A placement with exactly one module per function. Only the order is reusable when helpers have multiple owners. */
private typedef AssemblyPlacement = {
	final functions:Array<IrFunction>;
	final owners:Array<Int>;
	final counts:Array<Int>;
	final versions:Array<UnitVersion>;
}

/**
 * The last on-demand assembly (`collectCachedIr` over `IrDemandWalk`'s reached names): its functions, and what they were placed by.
 * `owners` is, by slot, the module the function is from; -1 for a declaration stub.
 */
private typedef ReachedPlacement = {
	final names:Array<String>;
	final stubs:Array<IrFunction>;
	final modules:Array<String>;
	final functions:Array<IrFunction>;
	final owners:Array<Int>;
	final counts:Array<Int>;
	final versions:Array<UnitVersion>;
}

/** Shared across session copies. Validate each module before reusing its part of the last assembly. */
class AssemblyOrder {
	/** The names in order, and their symbols' ids. */
	public var names(default, null):Array<String> = [];

	var ids:Array<Int> = [];

	/** By symbol id, the name's place in `names` plus one; 0 for a name it does not have. */
	final places:Array<Int> = [];

	// Later stages append generated functions to their working array. Never lend them the saved array.
	var placement:Null<AssemblyPlacement>;

	var reached:Null<ReachedPlacement>;

	public function releaseFunctions():Void {
		placement = null;
		reached = null;
	}

	public function new() {}

	/**
	 * Place each cached function directly in the last assembly's order. A missing or new name requires a new sort.
	 * When two modules hold a generated function, only its current owner's copy belongs in the assembly.
	 */
	public function arranged(modules:Map<String, ModuleState>, moduleNames:Array<String>,
			owned:(String) -> IrFunction):Null<Array<IrFunction>> {
		if (names.length == 0)
			return null;
		var previous = placement;
		placement = null;
		if (previous != null && previous.versions.length == moduleNames.length
			&& refresh(previous, modules, moduleNames)) {
			placement = previous;
			return previous.functions.copy();
		}
		var result:Array<Null<IrFunction>> = [], distinct = 0;
		var owners:Array<Int> = [], counts:Array<Int> = [], versions:Array<UnitVersion> = [], unique = true;
		owners.resize(names.length);
		result.resize(names.length);
		for (moduleName in moduleNames) {
			var state = modules.get(moduleName);
			if (state == null) {
				unique = false;
				continue;
			}
			var count = 0;
			versions.push(state.units.versionStamp());
			for (_ => unit in state.units.all) {
				var fn = unit.ir;
				if (fn == null)
					continue;
				var id = fn.symbol.id, place = id < places.length ? places[id] : 0;
				if (place == 0)
					return null;
				var slot = place - 1;
				if (result[slot] == null) {
					result[slot] = fn;
					owners[slot] = counts.length;
					count++;
					distinct++;
				} else {
					unique = false;
					result[slot] = owned(names[slot]);
				}
			}
			counts.push(count);
		}
		if (distinct != names.length)
			return null;
		var functions:Array<IrFunction> = cast result;
		if (unique)
			placement = {functions: functions.copy(), owners: owners, counts: counts, versions: versions};
		return functions;
	}

	/** The caller detaches the placement before patching it. A failed check discards all partial updates.
	 * Each changed module must fill exactly its old slots, once each. Other layouts go through full placement. */
	function refresh(last:AssemblyPlacement, modules:Map<String, ModuleState>, moduleNames:Array<String>):Bool {
		for (index in 0...moduleNames.length) {
			var state = modules.get(moduleNames[index]);
			if (state == null)
				return false;
			var version = state.units.versionStamp();
			if (last.versions[index] == version)
				continue;
			var count = 0;
			for (name => unit in state.units.all) {
				var fn = unit.ir;
				if (fn == null)
					continue;
				var id = fn.symbol.id, slot = id < places.length ? places[id] - 1 : -1;
				if (slot < 0 || last.owners[slot] != index || names[slot] != name)
					return false;
				last.functions[slot] = fn;
				count++;
			}
			if (count != last.counts[index])
				return false;
			last.versions[index] = version;
		}
		return true;
	}

	/**
	 * Keeps the on-demand assembly `keep` was just given, made of `reachedNames` and `stubs`, so that a build reaching the same
	 * ones places the functions of the modules it changed alone. Not when two modules hold one of its functions: which one's copy
	 * belongs in it can change without either module changing.
	 */
	public function keepReached(functions:Array<IrFunction>, reachedNames:Array<String>, stubs:Array<IrFunction>,
			modules:Map<String, ModuleState>, moduleNames:Array<String>):Void {
		reached = null;
		if (functions.length != names.length)
			return;
		var owners:Array<Int> = [], counts:Array<Int> = [], versions:Array<UnitVersion> = [];
		owners.resize(functions.length);
		for (slot in 0...owners.length)
			owners[slot] = -2;
		for (stub in stubs) {
			var id = stub.symbol.id, slot = id < places.length ? places[id] - 1 : -1;
			if (slot >= 0 && functions[slot] == stub)
				owners[slot] = -1;
		}
		for (index in 0...moduleNames.length) {
			var state = modules.get(moduleNames[index]);
			if (state == null)
				return;
			var count = 0;
			versions.push(state.units.versionStamp());
			for (_ => unit in state.units.all) {
				var fn = unit.ir;
				if (fn == null)
					continue;
				var id = fn.symbol.id, slot = id < places.length ? places[id] - 1 : -1;
				if (slot < 0 || owners[slot] == -1)
					continue;
				if (owners[slot] != -2 || functions[slot] != fn)
					return;
				owners[slot] = index;
				count++;
			}
			counts.push(count);
		}
		for (owner in owners)
			if (owner == -2)
				return;
		reached = {
			names: reachedNames,
			stubs: stubs,
			modules: moduleNames.copy(),
			functions: functions.copy(),
			owners: owners,
			counts: counts,
			versions: versions
		};
	}

	/**
	 * The functions of the kept on-demand assembly, those of the modules that changed since replaced, when it was made of these
	 * very `reachedNames` and `stubs` over these modules and each changed module fills exactly its old slots; else null.
	 */
	public function reachedAgain(reachedNames:Array<String>, stubs:Array<IrFunction>, modules:Map<String, ModuleState>,
			moduleNames:Array<String>):Null<Array<IrFunction>> {
		var last = reached;
		// A failed check discards all partial updates.
		reached = null;
		if (last == null || last.names != reachedNames || last.stubs != stubs
			|| last.modules.length != moduleNames.length)
			return null;
		for (index in 0...moduleNames.length) {
			var name = moduleNames[index], state = modules.get(name);
			if (state == null || last.modules[index] != name)
				return null;
			var version = state.units.versionStamp();
			if (last.versions[index] == version)
				continue;
			var count = 0;
			for (_ => unit in state.units.all) {
				var fn = unit.ir;
				if (fn == null)
					continue;
				var id = fn.symbol.id, slot = id < places.length ? places[id] - 1 : -1;
				if (slot < 0 || last.owners[slot] == -1)
					continue;
				if (last.owners[slot] != index || names[slot] != fn.name)
					return null;
				last.functions[slot] = fn;
				count++;
			}
			if (count != last.counts[index])
				return null;
			last.versions[index] = version;
		}
		reached = last;
		return last.functions.copy();
	}

	/** Keeps the order of `functions`, which are in name order, each name once. */
	public function keep(functions:Array<IrFunction>):Void {
		placement = null;
		reached = null;
		for (id in ids)
			places[id] = 0;
		names = [for (fn in functions) fn.name];
		ids = [for (fn in functions) fn.symbol.id];
		for (index in 0...ids.length) {
			var id = ids[index];
			while (places.length <= id)
				places.push(0);
			places[id] = index + 1;
		}
	}
}

/**
 * The sorted order of object names from the last `FrontendIrAssemblyPhase.programObjects` run: when a warm build has the
 * same object name set (which all body edits do), objects are placed directly by slot in O(N) without rebuilding maps or sorting.
 */
class ProgramObjectOrder {
	public var count(default, null) = 0;

	final slots:Map<String, Int> = [];
	final seenRound:Array<Int> = [];
	var round = 0;

	/**
	 * What the last `arranged` placed and gave: a build with the very objects, as a body edit has, takes its order. The modules'
	 * made objects are held by their stamps (`ModuleUnits.madeStamp`), which stand for them without looking through them.
	 */
	var lastDeclared:Null<Array<IrObject>> = null;

	var lastClosureObjects:Null<Map<String, IrObject>> = null;
	var lastMade:Null<Array<Null<UnitVersion>>> = null;
	var lastArranged:Null<Array<IrObject>> = null;

	public function new() {}

	/** The objects of `declared` and `closureObjects` (or those the modules' units made) in the kept order; takes `declared`. */
	public function arranged(declared:Array<IrObject>, closureObjects:Null<Map<String, IrObject>>,
			names:Array<String>, modules:Map<String, compiler.modules.ModuleState>):Null<Array<IrObject>> {
		if (count == 0)
			return null;
		var made:Null<Array<Null<UnitVersion>>> = closureObjects != null ? null : [for (name in names) {
			var state = modules.get(name);
			state == null ? null : state.units.madeStamp;
		}];
		var known = lastArranged, before = lastDeclared;
		if (known != null && before != null && closureObjects == lastClosureObjects && sameStamps(lastMade, made)
			&& sameObjects(before, declared))
			return known.copy();
		var mark = ++round, distinct = 0;
		var out:Array<Null<IrObject>> = [];
		out.resize(count);
		for (object in declared) {
			var slot = slots.get(object.name);
			if (slot == null)
				return null;
			if (seenRound[slot] != mark) {
				seenRound[slot] = mark;
				distinct++;
			}
			out[slot] = object;
		}
		if (closureObjects != null) {
			for (object in closureObjects) {
				var slot = slots.get(object.name);
				if (slot == null)
					return null;
				if (seenRound[slot] != mark) {
					seenRound[slot] = mark;
					distinct++;
				}
				out[slot] = object;
			}
		} else {
			for (name in names) {
				var state = modules.get(name);
				if (state != null && state.units.anyMade())
					for (_ => unit in state.units.all) {
						var made = unit.made;
						if (made != null)
							for (object in made) {
								var slot = slots.get(object.name);
								if (slot == null)
									return null;
								if (seenRound[slot] != mark) {
									seenRound[slot] = mark;
									distinct++;
								}
								out[slot] = object;
							}
					}
			}
		}
		if (distinct != count)
			return null;
		var result:Array<IrObject> = cast out;
		lastDeclared = declared;
		lastClosureObjects = closureObjects;
		lastMade = made;
		lastArranged = result.copy();
		return result;
	}

	static function sameObjects(left:Array<IrObject>, right:Array<IrObject>):Bool {
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	static function sameStamps(left:Null<Array<Null<UnitVersion>>>, right:Null<Array<Null<UnitVersion>>>):Bool {
		if (left == null || right == null)
			return left == right;
		if (left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index] != right[index])
				return false;
		return true;
	}

	public function release():Void {
		lastDeclared = null;
		lastClosureObjects = null;
		lastMade = null;
		lastArranged = null;
	}

	public function keep(sortedNames:Array<String>):Void {
		release();
		slots.clear();
		count = sortedNames.length;
		if (seenRound.length < count)
			seenRound.resize(count);
		for (i in 0...count)
			seenRound[i] = 0;
		round = 0;
		for (index in 0...count)
			slots.set(sortedNames[index], index);
	}
}

/**
 * A class's or structure's object as the session keeps it (`SessionState.irObjects`), with what it was made from. A class's
 * object is made again when the class's record (`declaration`) is another, or the inputs it was lowered under (`inputs`) are
 * others; a structure's (no declaration) when its fields' order or the inputs are others.
 */
class KeptObject {
	public final object:IrObject;
	public var declaration:Null<compiler.types.TypedAst.TypedClass>;
	public var inputs:ObjectInputs;

	public function new(object:IrObject, declaration:Null<compiler.types.TypedAst.TypedClass>, inputs:ObjectInputs) {
		this.object = object;
		this.declaration = declaration;
		this.inputs = inputs;
	}

	public static function same(left:KeptObject, right:KeptObject):Bool
		return compiler.ir.IrDeclarationEquality.sameObject(left.object, right.object);
}

/**
 * What a class's or structure's object reads of the program besides its declaration: the declarations its types resolve
 * against (abstracts' representations, bases' dynamic methods, fields' classes, the facts of value, generic and observable
 * classes), which the typer keeps the same object while no declaration changes (`SemanticProgram.replaceBodies`); the generic
 * owners its types lower to, which demand typing may ask for or drop with a body; and the target's layout and printers. A fact of
 * the session's database (`ObjectPublication.inputs`), which keeps last build's instance while it is the `same`: what was made
 * under these inputs holds while its inputs are this very object.
 */
class ObjectInputs {
	final declarations:Null<compiler.types.DeclarationIndex>;
	final genericOwnerAliases:Map<String, String>;
	public final abiTarget:String;
	public final printsStructures:Bool;

	public function new(declarations:Null<compiler.types.DeclarationIndex>, genericOwnerAliases:Map<String, String>,
			abiTarget:String, printsStructures:Bool) {
		this.declarations = declarations;
		this.genericOwnerAliases = genericOwnerAliases;
		this.abiTarget = abiTarget;
		this.printsStructures = printsStructures;
	}

	public function same(other:ObjectInputs):Bool {
		if (declarations == null || other.declarations == null || other.declarations != declarations
			|| other.abiTarget != abiTarget || other.printsStructures != printsStructures)
			return false;
		var count = 0;
		for (type => alias in genericOwnerAliases) {
			if (other.genericOwnerAliases.get(type) != alias)
				return false;
			count++;
		}
		for (_ in other.genericOwnerAliases)
			count--;
		return count == 0;
	}
}

/** Coordinates the reachable source graph through complete IR assembly across the frontend phases. */
class FrontendCompilation {
	/**
	 * The frontend, as a sequence of phases over one `FrontendBuild`. The graph has every module typing can call before anything is
	 * typed (`RuntimeType.programModules`, `RuntimeType.companionModules`), so the phases run once.
	 */
	public static function run(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>,
			snapshotDoneAt:Float, lowerToIr = true, indexSemantics = true):FrontendResult {
		var tables = throughTables(context, entryModule, token, rollbackModules, lowerToIr ?? true,
			indexSemantics ?? true);
		if (tables.result != null)
			return tables.result;
		// The tables phase ends once its frame is gone: a dead slot there may still name the typed program it let go.
		context.endPhase("tables");
		var build = tables.build;
		if (build == null)
			throw new InternalError("The frontend ended with neither a result nor a build to lower");
		FrontendIrAssemblyPhase.runIrPipeline(build);
		compiler.ir.IrBody.releaseEditScratch();
		if (!context.options.keepSession) {
			compiler.ir.IrPassScratch.releaseThreadScratch();
			compiler.ir.IrBodyBuilder.releaseThreadScratch();
			compiler.ir.IrSsaVariables.IrBuilderScratch.releaseThreadScratch();
			compiler.ir.passes.objects.IrDevirtualization.releaseThreadScratch();
			compiler.ir.passes.cleanup.IrSccp.releaseThreadScratch();
			compiler.ir.passes.scalars.IrEscapeSroa.releaseThreadScratch();
			compiler.ir.analysis.IrExactValues.releaseThreadScratch();
			compiler.ir.passes.arrays.IrBoundsCheckElimination.releaseThreadScratch();
			compiler.ir.passes.IrLicm.releaseThreadScratch();
			compiler.ir.passes.cleanup.IrGvn.releaseThreadScratch();
		}
		PeakProbe.mark("ir-done");
		context.endPhase("ir", false);
		FrontendIrAssemblyPhase.selectChangedFunctions(build);
		FrontendLoweringPhase.releaseTypedBodies(build);
		var irAssemblyDoneAt = now();
		build.allocationPhases.push(AllocationMeter.delta("ir-assembly", build.allocationAfterTyping,
			AllocationMeter.sample()));
		return result(build, build.ir, irAssemblyDoneAt, build.reusedPipeline, build.reuseMiss);
	}

	/** Releases metadata argument expressions held on typed declarations, in its own frame so `throughTables` keeps no local to `typed`. */
	static function releaseTypedMetadata(typed:Null<TypedProgram>):Void {
		if (typed == null)
			return;
		for (classDecl in typed.classes)
			for (field in classDecl.fields)
				compiler.syntax.AstFunctions.releaseMetadataExpressions(field.metadata);
		for (enumDecl in typed.enums) {
			compiler.syntax.AstFunctions.releaseMetadataExpressions(enumDecl.metadata);
			for (c in enumDecl.cases)
				compiler.syntax.AstFunctions.releaseMetadataExpressions(c.metadata);
		}
	}

	/**
	 * The frontend up to the IR tables: a result when the compile ends there, else the build to run the IR pipeline on. It runs in
	 * a frame of its own, which is gone by the time the IR passes run: a
	 * compile that keeps no session releases the typed program here, and a dead slot of a longer-lived frame would keep it alive.
	 */
	public static function throughTables(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>, lowerToIr:Bool, indexSemantics:Bool):{
				result:Null<FrontendResult>,
				build:Null<FrontendBuild>
			} {
		PeakProbe.mark("frontend-start");
		seedRuntimeModules(context);
		var build = new FrontendBuild(context, entryModule, token, rollbackModules, lowerToIr, indexSemantics);
		startPass(build);
		checkCancelled(token);
		FrontendGraphPhase.resolveGraph(build);
		context.moduleAnalyzer.releaseParseScratch();
		compiler.syntax.Lexer.releaseScratch();
		if (PeakProbe.on())
			PeakProbe.mark("graph-done",
				"modules=" + build.names.length + " loaded=" + context.state.modules.size()
				+ " parses=" + (context.parseCount - build.parseCountAtStart) + " parseMs="
				+ Math.round(context.parseMs - build.parseMsAtStart) + " parseBytes="
				+ (context.parseBytes - build.parseBytesAtStart));
		assembleSemantics(build);
		PeakProbe.mark("semantic-assembly-done");
		var retention = BuildRetentionPolicy.forFrontend(context, lowerToIr, build.indexSemantics, build.names);
		if (retention.releaseParsesAfterAssembly) {
			context.state.releaseParses();
			context.moduleAnalyzer.releaseLookupParses();
		}
		// Typing is the last substantial phase of a diagnostics-only check. Reclaim the parses before
		// it allocates bodies, while there is still work that can reuse their pages.
		if (retention.discardTypedBodies)
			context.endPhase("semantic-assembly");
		FrontendTypingPhase.typeProgram(build, retention);
		PeakProbe.mark("type-program-done");
		context.state.keepLifetimeGroups();
		if (retention.releaseBodiesAfterTyping) {
			SemanticAssembly.releaseBodies(build.semanticAssembly);
			context.state.releaseBodies();
			context.moduleAnalyzer.releaseLookupParses();
			if (retention.releaseExpressionsAfterTyping) {
				SemanticAssembly.releaseExpressions(build.semanticAssembly);
				context.state.releaseExpressions();
				releaseTypedMetadata(build.typedNew);
			}
		}
		// Parallel safety can read every body. Once it has run, warnings and lint use the facts recorded by typing.
		if (retention.discardTypedBodies) {
			for (fn in build.typed().functions)
				compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
			compiler.core.Parallel.releaseWorkers();
		} else
			context.endPhase("typing");
		TypingWarnings.publish(context, build.names, build.typed(), rollbackModules,
			build.semanticAssembly.defaultCopies, build.semanticAssembly.defaultUnits);
		FrontendTypingPhase.rebuildSemanticIndex(build,
			build.indexSemantics ? FrontendTypingPhase.typedFieldTypes(build) : null);
		PeakProbe.mark("semantic-index-done");
		if (retention.discardTypedBodies) {
			// No session or audit reads module units. Report the same invalidated functions as publishFunctions.
			var invalidated = build.semanticAssembly.invalidated;
			for (fn in build.typed().functions)
				if (invalidated.exists(fn.name) || (fn.origin != null && invalidated.exists(fn.origin)))
					build.retyped.push(fn.name);
			build.retyped = uniqueSorted(build.retyped);
			var end = AllocationMeter.sample();
			build.allocationAfterObjects = build.allocationAfterFunctions = build.allocationAfterIndexPublication = end;
			build.allocationBeforeModulePrune = build.allocationAfterModulePrune = build.allocationAfterPrune = end;
			build.irGenerationDoneAt = now();
			reportStages(build);
			finishTyping(build);
			checkCancelled(token);
			return {result: result(build, null, build.typingLoweringDoneAt, null, null), build: null};
		}
		if (lowerToIr || !context.analysisOnly)
			FrontendIrAssemblyPhase.publishObjects(build);
		else
			FrontendIrAssemblyPhase.skipObjects(build);
		PeakProbe.mark("objects-done");
		var oneShot = lowerToIr && context.session == null && !build.indexSemantics
			&& !context.options.checkReuse && !context.options.reverseTypingOrder && !context.state.compiledOnce
			&& context.state.typedDeclarations == null;
		if (oneShot) {
			FrontendLoweringPhase.publishFunctionsOneShot(build);
			PeakProbe.mark("publish-functions-done");
			reportStages(build);
			PeakProbe.mark("publish-done");
			finishTyping(build);
			checkCancelled(token);
			PeakProbe.mark("typing-done");
		} else {
			FrontendLoweringPhase.publishFunctions(build);
			PeakProbe.mark("publish-functions-done");
			FrontendTypingPhase.publishIndex(build);
			PeakProbe.mark("publish-index-done");
			FrontendPrunePhase.pruneCachedFunctions(build);
			PeakProbe.mark("prune-done");
			if (context.tolerateUnresolved && build.indexSemantics)
				FrontendTypingPhase.indexKeptBodies(build);
			var failure = build.failure;
			if (failure != null)
				FailedBodies.publishPartial(build, failure);
			FrontendIrAssemblyPhase.publishKeptStructures(build);
			FrontendLoweringPhase.generatePendingIr(build);
			PeakProbe.mark("pending-ir-done");
			reportStages(build);
			if (context.options.checkReuse) {
				FrontendLoweringPhase.checkReadersTyped(build);
				FrontendLoweringPhase.checkHelperCalls(build.context.state.modules, build.names);
				ModuleFunctionEdges.check(build.context.state, build.names, build.subjectModule,
					context.session == null ? null : context.session.unitIrFacts);
				for (name in build.names) {
					var state = build.context.state.modules.get(name);
					if (state != null)
						ModuleStructures.check(state, build.semanticAssembly.owners);
				}
			}
			PeakProbe.mark("publish-done");
			finishTyping(build);
			if (!lowerToIr) {
				FrontendIrAssemblyPhase.markStaleInitializers(build);
				return {
					result: result(build, null, build.typingLoweringDoneAt, null, null),
					build: null
				};
			}
			FrontendIrAssemblyPhase.collectCachedIr(build);
			checkCancelled(token);
			PeakProbe.mark("typing-done");
		}
		// A compile that keeps no session (or a one-shot store build) assembles the IR from the typed program alone; syntax is dead.
		if (retention.releaseSyntaxAfterTables) {
			context.state.releaseSyntax();
			context.moduleAnalyzer.releaseLookupParses();
			// `--check-reuse` prunes afresh from the assembly's functions after the IR is made.
			if (retention.releaseAssemblySyntaxAfterTables)
				SemanticAssembly.releaseSyntax(build.semanticAssembly);
		}
		FrontendIrAssemblyPhase.assembleTables(build);
		PeakProbe.mark("tables-done");
		var saveUnits = context.savesUnitsAfterTables;
		if (saveUnits != null) {
			var typed = build.typed();
			context.state.typedDeclarations = compiler.types.TypedDeclarations.of(typed);
			saveUnits(context.state);
			context.endSession();
			retention = context.retentionPolicy(lowerToIr, build.indexSemantics);
		}
		// The IR is made from the tables from here on: a compile that keeps no session lets the typed program go.
		if (retention.releaseTypedAfterTables) {
			build.generator.releaseScratch();
			build.typedNew = null;
			context.state.releaseTypedProgram();
			context.state.releaseFrontendRecords();
			context.state.staticReferences.clear();
			context.state.initializerInputs.clear();
			// The reads recorded while typing hold the facts they name; only a next build's invalidation reads them.
			build.reads = null;
			var semantic = context.state.semanticProgram;
			if (semantic != null)
				semantic.declarations.bindReads(null);
			// Nothing reads the typed bodies past the tables; live patching still reads the semantic program's parameter defaults.
			build.typedByName = [];
			build.extraOwners = null;
			build.keptPruneLedger = null;
			build.keptPruneOwners = null;
			build.declaredObjects = [];
			build.closureObjects = [];
			build.typedUnits = [];
			build.anonymousUnits = [];
			build.lintUnits = [];
			build.keptStructures = [];
			build.objectInputs = null;
			build.inferredSignatures = [];
			build.reindexedModules = [];
			build.currentSpecializedOwners = [];
			build.memberDemands = null;
			build.touchedModules = [];
			build.openedStructures = [];
			build.enumSpecializations = [];
			build.loweringFactsChanged = false;
			build.runtimeDependencies = [];
			build.releasedBodies.truncate(0);
			build.staticInitProbes = null;
			build.liveInitializers = [];
			build.demandReached = null;
			build.demandStubs = [];
			build.demandChangedUnits = [];
			build.demandPreviousIr = [];
			build.newlyTypedHelpers = [];
			build.cachedNames = [];
			build.semanticAssembly = SemanticAssembly.summaryOnly(build.semanticAssembly,
				context.options.checkReuse || HostEnv.variable("HAXEON_EXPLAIN_INVALIDATION") != null);
			// What the objects were made from holds the typed program.
			context.state.irObjects.clear();
			for (state in context.state.modules) {
				state.units.releaseTyped();
				if (!context.livePatching) {
					state.outline = null;
					if (state.diagnostics.length == 0)
						state.source.releaseText(!context.developmentMetadata);
				}
			}
			if (!context.livePatching) {
				context.state.semanticProgram = null;
				context.state.types.clear();
			}
		}
		return {result: null, build: build};
	}

	/** The clock of every timestamp and duration in `FrontendResult`: milliseconds. */
	static inline function now():Float
		return Clock.unixTime() * 1000.0;

	static inline function checkCancelled(token:Null<CancellationToken>):Void
		if (token != null)
			token.check();

	/** The allocation, time and parsing counters the pass report measures from. */
	static function startPass(build:FrontendBuild):Void {
		var context = build.context;
		build.allocationAtStart = AllocationMeter.sample();
		build.passStartedAt = now();
		build.parseMsAtStart = context.parseMs;
		build.parseBytesAtStart = context.parseBytes;
		build.parseCountAtStart = context.parseCount;
	}

	static function assembleSemantics(build:FrontendBuild):Void {
		build.semanticAssembly = SemanticAssembly.run(build.context, build.entryModule, build.token,
			build.rollbackModules,
			build.names, build.context.lowers, build.indexSemantics,
			unparsed -> FrontendGraphPhase.ensureParsedForAssembly(build, unparsed));
		build.frontendDoneAt = now();
		build.allocationAfterSemantic = AllocationMeter.sample();
	}

	/** Where the frontend's stages spent their time and allocation: `CompilationContext.frontendStages`. */
	static function reportStages(build:FrontendBuild):Void {
		var context = build.context;
		context.frontendStages = {
			stages: [
				stage("graph", build.frontendGraphDoneAt - build.passStartedAt,
					AllocationMeter.delta("graph", build.allocationAtStart, build.allocationAfterGraph)),
				stage("semantic-assembly", build.frontendDoneAt - build.frontendGraphDoneAt,
					AllocationMeter.delta("semantic", build.allocationAfterGraph, build.allocationAfterSemantic)),
				stage("signature-inference", build.analysisDoneAt - build.frontendDoneAt,
					AllocationMeter.delta("analysis", build.allocationAfterSemantic, build.allocationAfterAnalysis)),
				stage("typing", build.typingDoneAt - build.analysisDoneAt,
					AllocationMeter.delta("typing", build.allocationAfterAnalysis, build.allocationAfterProgramTyping)),
				stage("ir-generation", build.irGenerationDoneAt - build.typingDoneAt,
					AllocationMeter.delta("ir-generation", build.allocationAfterProgramTyping,
					AllocationMeter.sample()))
			],
			parseMs: context.parseMs - build.parseMsAtStart,
			parseBytes: context.parseBytes - build.parseBytesAtStart,
			parseCount: context.parseCount - build.parseCountAtStart
		};
	}

	/** The end of typing and lowering, and the allocation phases of the whole pass. */
	static function finishTyping(build:FrontendBuild):Void {
		build.typingLoweringDoneAt = now();
		var allocationAfterTyping = AllocationMeter.sample();
		build.allocationAfterTyping = allocationAfterTyping;
		var allocationPhases = [
			AllocationMeter.delta("graph", build.allocationAtStart, build.allocationAfterGraph),
			AllocationMeter.delta("semantic", build.allocationAfterGraph, build.allocationAfterSemantic),
			AllocationMeter.delta("typing-lowering", build.allocationAfterSemantic, allocationAfterTyping),
			AllocationMeter.delta("semantic-analysis", build.allocationAfterSemantic, build.allocationAfterAnalysis),
			AllocationMeter.delta("program-typing", build.allocationAfterAnalysis, build.allocationAfterProgramTyping),
			AllocationMeter.delta("typing-publication", build.allocationAfterProgramTyping, allocationAfterTyping),
			AllocationMeter.delta("publication-index-rebuild", build.allocationAfterProgramTyping,
				build.allocationAfterIndexRebuild),
			AllocationMeter.delta("publication-objects", build.allocationAfterIndexRebuild,
				build.allocationAfterObjects),
			AllocationMeter.delta("publication-functions", build.allocationAfterObjects,
				build.allocationAfterFunctions),
			AllocationMeter.delta("publication-index", build.allocationAfterFunctions,
				build.allocationAfterIndexPublication),
			AllocationMeter.delta("publication-prune", build.allocationAfterIndexPublication,
				build.allocationAfterPrune),
			AllocationMeter.delta("publication-prune-setup", build.allocationAfterIndexPublication,
				build.allocationBeforeModulePrune),
			AllocationMeter.delta("publication-prune-modules", build.allocationBeforeModulePrune,
				build.allocationAfterModulePrune),
			AllocationMeter.delta("publication-pending-ir", build.allocationAfterPrune, allocationAfterTyping)
		];
		for (phase in build.typerMetrics.allocationPhases)
			allocationPhases.push(phase);
		build.allocationPhases = allocationPhases;
	}

	static function result(build:FrontendBuild, ir:Null<IrProgram>, irAssemblyDoneAt:Float,
			reused:Null<PipelineSnapshot>, reuseMiss:Null<String>):FrontendResult {
		var context = build.context,
			semanticAssembly = build.semanticAssembly;
		return {
			ir: ir,
			moduleNames: build.names,
			typedProgram: build.typedNew,
			programFacts: build.generator.facts,
			nativeTypeDescriptors: build.nativeTypeDescriptors,
			checkedBodies: build.checkedBodies,
			failure: build.failure,
			retyped: build.retyped,
			invalidations: semanticAssembly.invalidations,
			regenerated: build.regenerated,
			typerMetrics: build.typerMetrics,
			frontendGraphDoneAt: build.frontendGraphDoneAt,
			semanticAliasMs: semanticAssembly.aliasSetupMs,
			semanticCanonicalizationMs: semanticAssembly.canonicalizationMs,
			semanticContributionReuseMs: semanticAssembly.contributionReuseMs,
			semanticContributionRebuildMs: semanticAssembly.contributionRebuildMs,
			semanticInvalidationMs: semanticAssembly.invalidationMs,
			semanticAllocatedBytes: semanticAssembly.allocatedBytes,
			scannedBodies: semanticAssembly.scannedBodies,
			graphParseMs: build.graphParseMs,
			graphDependencyMs: build.graphDependencyMs,
			graphInitializationMs: build.graphInitializationMs,
			frontendTypedFunctions: context.frontendTypedFunctions,
			frontendStages: context.frontendStages,
			irPassCosts: context.irPassCosts,
			frontendDoneAt: build.frontendDoneAt,
			analysisMs: build.analysisDoneAt - build.frontendDoneAt,
			irGenerationMs: build.irGenerationDoneAt - build.typingDoneAt,
			typingLoweringDoneAt: build.typingLoweringDoneAt,
			irAssemblyDoneAt: irAssemblyDoneAt,
			allocationPhases: build.allocationPhases,
			reused: reused,
			reuseMiss: reuseMiss
		};
	}

	/**
	 * The modules typing can call although no source names them, and cannot tell it will before bodies are typed, are part of
	 * every program that can have them (`RuntimeType.programModules`), so the graph is complete before anything is typed. One of
	 * them, the specialized map owner, also changes how types are represented: no body is ever typed without it. A program without
	 * a stdlib root has none of them, and can make no call into one. They are not roots of typing: a body of one is typed when
	 * the program reaches it (`DemandedBodies`, `ProgramTyper.typeReachedBodies`).
	 */
	static function seedRuntimeModules(context:CompilationContext):Void
		for (path in compiler.runtime.RuntimeType.programModules(context.isWasmTarget(), context.natives.has)) {
			var module = context.moduleAnalyzer.loadSourceModuleDependency(path);
			if (module != null && context.runtimeModules.indexOf(module) < 0)
				context.runtimeModules.push(module);
		}

	public static function uniqueSorted(names:Array<String>):Array<String> {
		std.Comparison.sort(names);
		var result:Array<String> = [];
		for (name in names)
			if (result.length == 0 || result[result.length - 1] != name)
				result.push(name);
		return result;
	}

	/**
	 * The generic function's specialization of `state` that function `name` is, or was made inside (a lambda, a helper, which its
	 * module holds with it), or null for none.
	 */
	public static function functionSpecializationOf(state:ModuleState, name:String):Null<String> {
		var current = name;
		while (true) {
			var fn = state.units.typed(current);
			if (fn == null || fn.physicalOwner != null)
				return null;
			if (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization)
				return current;
			var origin = fn.origin;
			if (origin == null)
				return null;
			current = origin;
		}
	}

	/** Whether two functions name the same classes and enums, in the same order. */
	public static function sameTypeMentions(left:TypeMentions, right:TypeMentions):Bool
		return compiler.ir.Ir.IrObjectTools.sameNames(left.classes, right.classes)
			&& compiler.ir.Ir.IrObjectTools.sameNames(left.enums, right.enums);

	/**
	 * The classes and specialized-enum candidates `fn` names in its signature, values, type values and globals, each
	 * once: what `retainedFromPrevious` reads of a function, through the edges of its module (`ModuleFunctionEdges`), which
	 * read it once per change of the function.
	 */
	public static function typeMentions(fn:IrFunction):TypeMentions
		return typeMentionsBody(fn, fn.encodedBody());

	/** `typeMentions` over an already-fetched `body`, avoiding a second decode of a packed function. */
	public static function typeMentionsBody(fn:IrFunction, body:compiler.ir.IrBody):TypeMentions {
		var names:TypeMentions = {classes: [], enums: []};
		function add(mention:String):Void
			if (names.classes.indexOf(mention) < 0)
				names.classes.push(mention);
		function addEnum(mention:String):Void
			if (names.enums.indexOf(mention) < 0)
				names.enums.push(mention);
		function visitType(type:IrType):Void
			switch type {
				case Obj(symbol):
					add(symbol.name());
				case Enum(symbol):
					addEnum(symbol.name());
				case Array(element), Iterator(element), Nullable(element):
					visitType(element);
				case Function(arguments, value):
					for (argument in arguments)
						visitType(argument);
					visitType(value);
				default:
			}
		for (argument in fn.arguments)
			visitType(argument.type);
		visitType(fn.result);
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output = body.output(row);
				if (output.exists())
					visitType(body.valueType(output));
				for (index in 0...body.operandCount(row))
					visitType(body.valueType(body.operand(row, index)));
				switch body.opcode(row) {
					case compiler.ir.IrOpcode.TypeValue:
						visitType(IrTypeIds.type(body.aux(row)));
					case compiler.ir.IrOpcode.GlobalGet, compiler.ir.IrOpcode.GlobalSet:
						var owner = compiler.core.QualifiedName.parent(body.symbol(row).name);
						if (owner != null && !owner.isEmpty())
							add(owner);
					default:
				}
				row = body.nextRow(row);
			}
		}
		return names;
	}

	/** The functions `fn` calls or takes a static closure of, each once, in the order its body mentions them. */
	public static function callsIn(fn:IrFunction):Array<String>
		return callsInBody(fn.encodedBody());

	/** `callsIn` over an already-fetched `body`, avoiding a second decode of a packed function. */
	public static function callsInBody(body:compiler.ir.IrBody):Array<String> {
		var found:Array<String> = [];
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var op = body.opcode(row);
				if (op == compiler.ir.IrOpcode.Call || op == compiler.ir.IrOpcode.StaticClosure) {
					var callee = body.symbol(row).name;
					if (found.indexOf(callee) < 0)
						found.push(callee);
				}
				row = body.nextRow(row);
			}
		}
		return found;
	}

	static function stage(name:String, ms:Float, allocation:PhaseAllocation):{
		name:String,
		ms:Float,
		allocation:PhaseAllocation
	} return {
		name: name,
		ms: ms,
		allocation: allocation
	};

	/** One frontend pass as a line: for each stage its time, bytes, objects and collections (with their time), then the parsing inside it. */
	public static function stagesReport(costs:FrontendStages):String {
		var parts = [], parseMs = costs.parseMs, parseBytes = costs.parseBytes, parseCount = costs.parseCount;
		for (stage in costs.stages) {
			var a = stage.allocation;
			parts.push('${stage.name}=${Math.round(stage.ms)}ms/${Math.round(a.bytes / 1048576.0)}MB/${Math.round(a.count / 1000.0)}k/${Math.trunc(a.collections)}gc(${Math.round(a.markMicros / 1000.0)}ms)');
		}
		parts.push('parse-within=${Math.round(parseMs)}ms/${Math.round(parseBytes / 1048576.0)}MB/${Math.round(parseCount / 1000.0)}k');
		return parts.join(" ");
	}
}
