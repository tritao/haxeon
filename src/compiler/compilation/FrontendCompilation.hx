package compiler.compilation;
import compiler.core.Maps;
import compiler.ir.model.IrTypeIds;
import compiler.syntax.CanonicalDigest.PositionsCount;

import compiler.abi.PositionalName;
import compiler.compilation.ModuleFunctionEdges.RetentionEntry;
import compiler.compilation.PipelineSnapshot.PipelineInputs;
import compiler.core.AllocationMeter;
import compiler.core.AllocationMeter.AllocationSnapshot;
import compiler.core.AllocationMeter.PhaseAllocation;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.PeakProbe;
import compiler.core.PhaseCollections;
import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.ir.gen.IrGenerator;
import compiler.ir.model.Ir.IrCNative;
import compiler.ir.model.Ir.IrEnum;
import compiler.ir.model.Ir.IrInterface;
import compiler.ir.model.Ir.IrNative;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.Ir.IrProgram;
import compiler.ir.model.Ir.IrStaticField;
import compiler.ir.model.Ir.IrType;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrSymbol;
import compiler.ir.pipeline.IrProgramAssembler;
import compiler.ir.tools.IrInstrumentation.IrInstrumentationScope;
import compiler.modules.ModuleReachability;
import compiler.modules.ModuleState;
import compiler.semantic.LambdaName;
import compiler.semantic.ModuleAnalyzer;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticAssembly;
import compiler.semantic.SemanticAssembly.SemanticAssemblyResult;
import compiler.semantic.SemanticProgram;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstProgram;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.Typer;
import compiler.types.Typer.TyperPhaseMetrics;
import compiler.types.typing.EnumRuntimeType;
import compiler.types.typing.RetainedFromPrevious;
import compiler.types.typing.TypingFailure;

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

/**
 * One frontend build: its inputs, what its phases hand to each other, and the time and allocation readings taken at the phase
 * boundaries. `FrontendCompilation.run` makes one per compile.
 */
private class FrontendBuild {
	public final context:CompilationContext;
	public final entryModule:String;
	public final token:Null<CancellationToken>;
	public final rollbackModules:Map<String, ModuleState>;
	public final lowerToIr:Bool;
	public final indexSemantics:Bool;

	// The start of the pass.
	public var allocationAtStart:AllocationSnapshot;
	public var passStartedAt:Float;
	public var parseMsAtStart:Float;
	public var parseBytesAtStart:Float;
	public var parseCountAtStart:Float;

	// The module graph.
	public var names:Array<String>;
	public var initializationClasses:Array<String>;
	public var graphParseMs = 0.0;
	public var graphDependencyMs = 0.0;
	public var graphInitializationMs = 0.0;
	public var frontendGraphDoneAt:Float;
	public var allocationAfterGraph:AllocationSnapshot;

	// Semantic assembly.
	public var semanticAssembly:SemanticAssemblyResult;
	public var frontendDoneAt:Float;
	public var allocationAfterSemantic:AllocationSnapshot;

	// Signature inference and typing.
	public var allocationAfterAnalysis:AllocationSnapshot;
	public var analysisDoneAt:Float;
	public var typingDoneAt:Float;
	public var allocationAfterProgramTyping:AllocationSnapshot;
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
	public var typerMetrics:TyperPhaseMetrics;
	public var generator:IrGenerator;
	public var runtimeDependencies:Array<{
		var functionName:String;
		var target:String;
	}>;
	public var keyPathUses:Map<String, Map<String, Bool>>;
	public var typedUnits:Map<String, Bool>;

	/** The structures each unit met in this build's typing, which its module keeps (`publishStructures`). */
	public var anonymousUnits:Map<String, Array<compiler.types.TypedAst.TypedAnonymous>> = [];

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

	// Publication of the typed program, pruning and IR generation.
	public var reindexedModules:Map<String, Bool>;
	public var allocationAfterIndexRebuild:AllocationSnapshot;
	public var retyped:Array<String>;
	public var regenerated:Array<String>;

	/** The functions this build lowered to IR, whose typed bodies it lets go once its IR is assembled (`releaseTypedBodies`). */
	public final releasedBodies:Array<compiler.types.TypedAst.TypedFunction> = [];

	public var currentSpecializedOwners:Map<String, Bool>;

	/**
	 * The objects of the classes and structures of the typed program (`publishObjects`), and of the structures only kept units met
	 * (`publishKeptStructures`).
	 */
	public var declaredObjects:Array<IrObject>;

	/** What this build's objects are made under (`publishObjects`), or null in a build that makes none. */
	public var objectInputs:Null<ObjectInputs> = null;

	/** The objects this build's typing made for closures, by name, which `publishFunctions` keeps with the functions that made them. */
	public var closureObjects:Map<String, IrObject>;

	/** The value objects' layouts on the canonical ABI, by name, which the inline enum lowering reads (`publishObjects`). */
	public var canonicalObjects:Map<String, IrObject>;
	public var allocationAfterObjects:AllocationSnapshot;
	public var typedByName:Map<String, compiler.types.TypedAst.TypedFunction>;
	public var touchedModules:Map<String, Bool>;
	public var allocationAfterFunctions:AllocationSnapshot;
	public var allocationAfterIndexPublication:AllocationSnapshot;
	public var allocationBeforeModulePrune:AllocationSnapshot;
	public var allocationAfterModulePrune:AllocationSnapshot;
	public var allocationAfterPrune:AllocationSnapshot;
	public var irGenerationDoneAt:Float;
	public var typingLoweringDoneAt:Float;
	public var allocationAfterTyping:AllocationSnapshot;
	public var allocationPhases:Array<PhaseAllocation>;

	// The input of the IR pipeline.
	public var cachedNames:Array<String>;
	public var cached:Array<IrFunction>;
	public var irNatives:Array<IrNative>;
	public var irCNatives:Array<IrCNative>;
	public var instrumentScope:Null<IrInstrumentationScope>;
	public var objects:Array<IrObject>;
	public var interfaces:Array<IrInterface>;
	public var enums:Array<IrEnum>;
	public var staticFields:Array<IrStaticField>;
	public var initializers:Array<IrFunction>;
	public var reflectable:Array<String>;

	// The IR pipeline and what it changed.
	public var ir:IrProgram;
	public var inlinerChanged:Array<String>;
	public var reusedPipeline:Null<PipelineSnapshot>;
	public var reuseMiss:Null<String>;
	public var matchesPrevious:Bool;
	public var checkingReuse:Bool;

	public function new(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>, lowerToIr:Bool, indexSemantics:Bool) {
		this.context = context;
		this.entryModule = entryModule;
		this.token = token;
		this.rollbackModules = rollbackModules;
		this.lowerToIr = lowerToIr;
		this.indexSemantics = indexSemantics;
	}
}

/** What a previous IR function names that `FrontendCompilation.retainedFromPrevious` may retain: classes and enums, each once. */
typedef TypeMentions = {
	final classes:Array<String>;
	final enums:Array<String>;
}

/** What the prune of one module finds (`FrontendCompilation.pruneModule`). */
typedef ModulePrune = {
	/** The cached functions it drops. */
	final removed:Array<String>;

	/** The generated functions it keeps and gives the module as owner, in the order it found them, a function more than once. */
	final kept:Array<String>;
}

/** `--check-reuse`: what pruning every module afresh finds (`FrontendCompilation.freshPrune`). */
typedef FreshPrune = {
	/** By module, the functions it keeps. */
	final kept:Map<String, Array<String>>;

	/** The owners after it. */
	final owners:Map<String, String>;
}

/** Pre-computed line starts, ends and texts of one `SourceFile`, built once per file during `carryTolerated`. */
private typedef SourceLineIndex = {
	final file:compiler.core.Source.SourceFile;
	final starts:Array<Int>;
	final ends:Array<Int>;
	final texts:Array<String>;
	final byText:Map<String, Array<Int>>;
}

/**
 * The names of the functions the last assembly started from, in name order (`FrontendCompilation.collectCachedIr`): a build whose
 * functions have the same names takes the order instead of sorting them, which was most of what collecting them cost. It is a
 * function of the names alone, so every copy of the session state shares it (`SessionState.assemblyOrder`).
 */
class AssemblyOrder {
	/** The names in order, and their symbols' ids. */
	public var names(default, null):Array<String> = [];

	var ids:Array<Int> = [];

	/** By symbol id, the name's place in `names` plus one; 0 for a name it does not have. */
	final places:Array<Int> = [];

	/** By symbol id, the last `arranged` that met the name. */
	final met:Array<Int> = [];

	/** By place, the index in its `functions` of the function `arranged` gives the name, or -1 for the one `owned` gives. */
	final chosen:Array<Int> = [];

	var round = 0;

	public function new() {}

	/**
	 * `functions` in the kept order, one per name, when they have its names; else null. A name two modules hold (a helper the
	 * module that asked for it first held before) is the function `owned` gives it.
	 */
	public function arranged(functions:Array<IrFunction>, owned:String->IrFunction):Null<Array<IrFunction>> {
		if (functions.length < names.length)
			return null;
		var mark = ++round, distinct = 0;
		chosen.resize(names.length);
		for (index in 0...functions.length) {
			var id = functions[index].symbol.id, place = id < places.length ? places[id] : 0;
			if (place == 0)
				return null;
			if (met[id] == mark)
				chosen[place - 1] = -1;
			else {
				met[id] = mark;
				chosen[place - 1] = index;
				distinct++;
			}
		}
		if (distinct != names.length)
			return null;
		return [for (place in 0...names.length) {
			var index = chosen[place];
			index < 0 ? owned(names[place]) : functions[index];
		}];
	}

	/** Keeps the order of `functions`, which are in name order, each name once. */
	public function keep(functions:Array<IrFunction>):Void {
		for (id in ids)
			places[id] = 0;
		names = [for (fn in functions) fn.name];
		ids = [for (fn in functions) fn.symbol.id];
		for (index in 0...ids.length) {
			var id = ids[index];
			while (places.length <= id) {
				places.push(0);
				met.push(0);
			}
			places[id] = index + 1;
		}
	}
}

/** Builds and validates the reachable source graph through complete IR assembly. */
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
		return compiler.ir.model.IrDeclarationEquality.sameObject(left.object, right.object);
}

/**
 * What a class's or structure's object reads of the program besides its declaration: the declarations its types resolve
 * against (abstracts' representations, bases' dynamic methods, fields' classes, the facts of value, generic and observable
 * classes), which the typer keeps the same object while no declaration changes (`SemanticProgram.replaceBodies`); the generic
 * owners its types lower to, which demand typing may ask for or drop with a body; and the target's layout and printers.
 */
class ObjectInputs {
	final declarations:Null<compiler.types.DeclarationIndex>;
	final genericOwnerAliases:Map<String, String>;
	public final abiTarget:String;
	public final printsStructures:Bool;

	/** The inputs last compared with these (`holds`), and whether they are the same. */
	var compared:Null<ObjectInputs> = null;

	var comparedHolds = false;

	public function new(declarations:Null<compiler.types.DeclarationIndex>, genericOwnerAliases:Map<String, String>,
			abiTarget:String, printsStructures:Bool) {
		this.declarations = declarations;
		this.genericOwnerAliases = genericOwnerAliases;
		this.abiTarget = abiTarget;
		this.printsStructures = printsStructures;
	}

	/**
	 * Whether an object made under `made` holds under these inputs. The kept objects' inputs are compared once per instance (all but
	 * always last build's, one instance).
	 */
	public function holds(made:ObjectInputs):Bool {
		if (made == this)
			return true;
		if (made != compared) {
			compared = made;
			comparedHolds = made.same(this);
		}
		return comparedHolds;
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

class FrontendCompilation {
	/**
	 * The frontend, as a sequence of phases over one `FrontendBuild`. The graph has every module typing can call before anything is
	 * typed (`RuntimeType.programModules`, `RuntimeType.companionModules`), so the phases run once.
	 */
	public static function run(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>,
			snapshotDoneAt:Float, ?lowerToIr = true, ?indexSemantics = true):FrontendResult {
		var tables = throughTables(context, entryModule, token, rollbackModules, lowerToIr, indexSemantics);
		if (tables.result != null)
			return tables.result;
		var build = tables.build;
		if (build == null)
			throw new InternalError("The frontend ended with neither a result nor a build to lower");
		runIrPipeline(build);
		PeakProbe.mark("ir-done");
		PhaseCollections.end("ir", context.options.phaseCollections);
		selectChangedFunctions(build);
		releaseTypedBodies(build);
		var irAssemblyDoneAt = now();
		build.allocationPhases.push(AllocationMeter.delta("ir-assembly", build.allocationAfterTyping,
			AllocationMeter.sample()));
		return result(build, build.ir, irAssemblyDoneAt, build.reusedPipeline, build.reuseMiss);
	}

	/**
	 * The IR of `fn`, whose body a build let go (`releaseTypedBodies`): the IR the database holds under its name, which that build
	 * made from the body. A helper a build takes as it is from the last build is published so, wherever it is published.
	 */
	static function releasedIr(generation:compiler.query.ComputedQueryKind<IrFunction>,
			fn:compiler.types.TypedAst.TypedFunction):IrFunction {
		var kept = generation.kept(IrSymbol.of(fn.name).id);
		if (kept == null)
			throw new InternalError('the released function ${fn.name} has no IR in the session');
		return kept;
	}

	/**
	 * Lets go of the typed bodies of the functions this build lowered (`FrontendBuild.releasedBodies`), in place, keeping what each
	 * body reached (`TypedFunction.releasedReaches`): nothing reads a typed body once its function has IR, which a build keeps
	 * until the function is typed again, and typing it again (an edit of its file, or a read that changed) makes a new body. A
	 * helper a later build takes as it is (`TypingSession.keptHelper`) is published with the IR the database holds for it, not
	 * generated again. A build that is not taken leaves the functions it typed unreachable.
	 */
	static function releaseTypedBodies(build:FrontendBuild):Void
		for (fn in build.releasedBodies) {
			fn.releasedReaches = compiler.types.TypedAst.TypedReaches.ofFunction(fn);
			compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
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
	static function throughTables(context:CompilationContext, entryModule:String, token:Null<CancellationToken>,
			rollbackModules:Map<String, ModuleState>, lowerToIr:Bool, indexSemantics:Bool):{
				result:Null<FrontendResult>,
				build:Null<FrontendBuild>
			} {
		PeakProbe.mark("frontend-start");
		seedRuntimeModules(context);
		var build = new FrontendBuild(context, entryModule, token, rollbackModules, lowerToIr, indexSemantics);
		startPass(build);
		checkCancelled(token);
		resolveGraph(build);
		if (PeakProbe.on())
			PeakProbe.mark("graph-done",
				"modules=" + build.names.length + " loaded=" + Lambda.count(context.state.modules)
				+ " parses=" + (context.parseCount - build.parseCountAtStart) + " parseMs="
				+ Math.round(context.parseMs - build.parseMsAtStart) + " parseBytes="
				+ (context.parseBytes - build.parseBytesAtStart));
		assembleSemantics(build);
		PeakProbe.mark("semantic-assembly-done");
		var dropsSyntax = !context.options.keepSession || context.releaseSyntaxAfterTyping;
		if (lowerToIr && !context.options.keepSession && !build.indexSemantics) {
			context.state.releaseParses();
			context.moduleAnalyzer.releaseLookupParses();
		}
		typeProgram(build);
		PeakProbe.mark("type-program-done");
		// A compile that keeps no session (or a one-shot store build that never compiles again in this process) lowers the typed
		// program alone: syntax bodies are dead once typing ends, so their owners release them before typing's collection.
		context.state.keepLifetimeGroups();
		if (lowerToIr && !context.options.keepSession) {
			SemanticAssembly.releaseBodies(build.semanticAssembly);
			context.state.releaseBodies();
			context.moduleAnalyzer.releaseLookupParses();
			if (!context.livePatching && !context.options.checkReuse) {
				SemanticAssembly.releaseExpressions(build.semanticAssembly);
				context.state.releaseExpressions();
				releaseTypedMetadata(build.typedNew);
			}
		}
		// Typing ends here: its scopes, flow facts and resolutions are dead, and publication lowers the typed program it left.
		PhaseCollections.end("typing", context.options.phaseCollections);
		if (build.semanticAssembly.settledFromStore != true)
			TypingWarnings.publish(context, entryModule, build.names, build.typed(), rollbackModules,
				build.semanticAssembly.defaultCopies, build.semanticAssembly.defaultUnits);
		rebuildSemanticIndex(build, build.indexSemantics ? typedFieldTypes(build) : null);
		PeakProbe.mark("semantic-index-done");
		if (lowerToIr || !context.analysisOnly)
			publishObjects(build);
		else
			skipObjects(build);
		PeakProbe.mark("objects-done");
		var oneShot = lowerToIr && !context.options.keepSession && !build.indexSemantics
			&& !context.options.checkReuse && !context.options.reverseTypingOrder && !context.state.compiledOnce;
		if (oneShot) {
			publishFunctionsOneShot(build);
			PeakProbe.mark("publish-functions-done");
			reportStages(build);
			PeakProbe.mark("publish-done");
			finishTyping(build);
			checkCancelled(token);
			PeakProbe.mark("typing-done");
		} else {
			publishFunctions(build);
			PeakProbe.mark("publish-functions-done");
			publishIndex(build);
			PeakProbe.mark("publish-index-done");
			pruneCachedFunctions(build);
			PeakProbe.mark("prune-done");
			publishKeptStructures(build);
			generatePendingIr(build);
			PeakProbe.mark("pending-ir-done");
			reportStages(build);
			if (context.options.checkReuse) {
				checkHelperCalls(build.context.state.modules, build.names);
				ModuleFunctionEdges.check(build.context.state, build.names);
				for (name in build.names) {
					var state = build.context.state.modules.get(name);
					if (state != null)
						ModuleStructures.check(state, build.semanticAssembly.owners);
				}
			}
			PeakProbe.mark("publish-done");
			finishTyping(build);
			if (!lowerToIr)
				return {
					result: result(build, null, build.typingLoweringDoneAt, null, null),
					build: null
				};
			collectCachedIr(build);
			checkCancelled(token);
			PeakProbe.mark("typing-done");
		}
		// A compile that keeps no session (or a one-shot store build) assembles the IR from the typed program alone; syntax is dead.
		if (dropsSyntax) {
			context.state.releaseSyntax();
			context.moduleAnalyzer.releaseLookupParses();
			// `--check-reuse` prunes afresh from the assembly's functions after the IR is made.
			if (!context.options.checkReuse)
				SemanticAssembly.releaseSyntax(build.semanticAssembly);
		}
		assembleTables(build);
		PeakProbe.mark("tables-done");
		// The IR is made from the tables from here on: a compile that keeps no session lets the typed program go.
		if (!context.options.keepSession) {
			build.generator.releaseScratch();
			build.typedNew = null;
			context.state.lastTypedProgram = null;
			context.state.lastProgramFacts = null;
			context.state.typedDeclarations = null;
			context.state.releaseIncrementalRecords();
			context.state.staticReferences.clear();
			context.state.initializerInputs.clear();
			// The reads recorded while typing hold the facts they name; only a next build's invalidation reads them.
			build.reads = null;
			var semantic = context.state.semanticProgram;
			if (semantic != null)
				semantic.declarations.bindReads(null);
			// Nothing reads the typed bodies past the tables; live patching still reads the semantic program's parameter defaults.
			build.typedByName = [];
			build.declaredObjects = [];
			build.closureObjects = [];
			build.typedUnits = [];
			build.anonymousUnits = [];
			build.keptStructures = [];
			build.objectInputs = null;
			build.inferredSignatures = [];
			build.reindexedModules = [];
			build.currentSpecializedOwners = [];
			build.touchedModules = [];
			build.keyPathUses = [];
			build.runtimeDependencies = [];
			build.releasedBodies.truncate(0);
			build.cachedNames = [];
			build.semanticAssembly = SemanticAssembly.summaryOnly(build.semanticAssembly,
				context.options.checkReuse || Sys.getEnv("HAXEON_EXPLAIN_INVALIDATION") != null);
			// What the objects were made from holds the typed program.
			context.state.irObjects.clear();
			for (state in context.state.modules) {
				state.units.releaseTyped();
				state.functionEdges = null;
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
		PhaseCollections.end("tables", context.options.phaseCollections);
		return {result: null, build: build};
	}

	/** The clock of every timestamp and duration in `FrontendResult`: milliseconds. */
	static inline function now():Float
		return Sys.time() * 1000.0;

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

	/** The reachable modules and the classes in initialization order: the cached reachability when nothing it read changed. */
	static function sortedModuleNames(modules:Map<String, ModuleState>):Array<String> {
		var names = [for (name in modules.keys()) name];
		names.sort(Reflect.compare);
		return names;
	}

	static function resolveGraph(build:FrontendBuild):Void {
		var context = build.context,
			entryModule = build.entryModule,
			token = build.token,
			modules = context.state.modules,
			graph = context.graph;
		// Placeholders go when this pass does not tolerate unresolved names (so strict checks like `validate` never see them)
		// or before names are resolved again for a changed set of modules, so none shadows a module that is now there;
		// reachability makes them again for what is still missing.
		if (!context.tolerateUnresolved || context.state.moduleSetChanges.length > 0)
			for (placeholder in ModuleReachability.removePlaceholders(modules))
				releasePlaceholder(context, placeholder);
		var addedNames:Null<Map<String, Bool>> = null,
			addedKeys:Null<Map<Int, Bool>> = null;
		if (context.state.storedModules.hasPendingOutlines() && context.state.moduleSetChanges.length > 0) {
			addedNames = [];
			addedKeys = [];
			for (name in context.state.moduleSetChanges)
				if (!context.state.storedModules.hadStoredModule(name)) {
					addedNames.set(name, true);
					addedKeys.set(ModuleAnalyzer.resolutionReadKey(name), true);
					addedKeys.set(ModuleAnalyzer.resolutionReadKey(QualifiedName.parentOrEmpty(name) + ".*"), true);
				}
			if (Maps.isEmpty(addedNames)) {
				addedNames = null;
				addedKeys = null;
			}
		}
		resolveAgainAfterModuleSetChanges(build);
		// The graph walk parses what it reaches one module at a time; with `--parse-threads`, every module that needs it is parsed first,
		// on that many threads.
		if (context.options.parseThreads > 1)
			context.moduleAnalyzer.prefetchParses([for (name in sortedModuleNames(modules)) {
				var state = modules.get(name);
				if (state != null && state.ast == null && state.outline == null
					&& !context.state.storedModules.hadStoredModule(name))
					state;
			}], context.options.parseThreads);
		// What is reachable depends on the roots as much as on the entry (an analysis can add roots of its own).
		var graphRoots = context.rootModules.concat(context.runtimeModules),
			reachabilityKey = entryModule + "\n" + graphRoots.join("\n"),
			names:Array<String> = [],
			initializationClasses:Array<String> = [],
			cachedReachability = context.state.cachedReachability(reachabilityKey),
			reuseGraph = cachedReachability != null,
			// A module analyzed again since the graph was cached has dependencies of its own (`cacheReachability`), and may
			// declare other classes.
			analyzedAgain:Array<String> = [];
		if (cachedReachability != null)
			for (name in cachedReachability.names) {
				var state = modules.get(name);
				if (state == null) {
					reuseGraph = false;
					break;
				}
				var current:ModuleState = state;
				if (current.ast == null) {
					var restored = tryRestoreOutline(build, current, addedNames, addedKeys);
					current = restored != null ? restored : parseReached(build, name);
				}
				var cached = cachedReachability.dependencies.get(name);
				if (cached != current.dependencies)
					analyzedAgain.push(name);
				if (!SessionState.sameDependencies(cached, current.dependencies))
					reuseGraph = false;
			}
		if (reuseGraph && cachedReachability != null) {
			names = cachedReachability.names.copy();
			var classes = cachedReachability.classes, sameClasses = true;
			for (name in analyzedAgain)
				if (!SessionState.sameDependencies(classes.get(name), classesOf(modules, name)))
					sameClasses = false;
			if (sameClasses) {
				initializationClasses = cachedReachability.initializationClasses.copy();
				if (analyzedAgain.length > 0)
					context.state.cacheReachability(reachabilityKey, names, initializationClasses, classes);
			} else {
				classes = [for (name in names) name => classesOf(modules, name)];
				initializationClasses = initializationOrder(names, classes);
				context.state.cacheReachability(reachabilityKey, names, initializationClasses, classes);
			}
			if (context.tolerateUnresolved)
				context.moduleAnalyzer.suggestImports(ModuleReachability.reportMissing(modules, names,
					name -> context.state.writableState(name, build.rollbackModules)));
		} else {
			var reachability = new ModuleReachability(modules, entryModule, graphRoots, context.tolerateUnresolved);
			var parseThreads = context.options.parseThreads > 1
				? context.options.parseThreads : compiler.ir.pipeline.IrFunctionStages.irThreads();
			while (reachability.hasNext(token)) {
				if (parseThreads > 1) {
					var wave:Array<ModuleState> = [reachability.next()];
					while (reachability.hasNext(token))
						wave.push(reachability.next());
					var unparsed = [
						for (state in wave)
							if (state.ast == null && tryRestoreOutline(build, state, addedNames, addedKeys) == null)
							state
					];
					if (unparsed.length >= 8) {
						var prefetchStarted = now();
						context.moduleAnalyzer.prefetchParses(unparsed, parseThreads);
						build.graphParseMs += now() - prefetchStarted;
					}
					for (reachableState in wave) {
						var latest = modules.get(reachableState.name);
						var current = latest != null ? latest : reachableState;
						var parsed = current.ast == null && current.outline == null
							? parseReached(build, current.name) : current;
						reachability.includeDependencies(parsed);
					}
				} else {
					var reachableState = reachability.next();
					if (reachableState.ast == null) {
						var restored = tryRestoreOutline(build, reachableState, addedNames, addedKeys);
						reachableState = restored != null ? restored : parseReached(build, reachableState.name);
					}
					reachability.includeDependencies(reachableState);
				}
			}
			try names = reachability.finish(token,
				name -> context.state.writableState(name, build.rollbackModules)) catch (error:CompileError) {
					context.moduleAnalyzer.suggestImports(error.diagnostics);
					throw error;
				}
			// An editor's analysis went on past what is missing: its diagnostics offer imports as a failed build's would.
			if (reachability.missing.length > 0)
				context.moduleAnalyzer.suggestImports(reachability.missing);
			for (placeholder in reachability.unreached)
				releasePlaceholder(context, placeholder);
			var initializationStartedAt = now();
			graph.rebuild(modules);
			var classes = [for (name in names) name => classesOf(modules, name)];
			initializationClasses = initializationOrder(names, classes);
			context.state.cacheReachability(reachabilityKey, names, initializationClasses, classes);
			build.graphInitializationMs = now() - initializationStartedAt;
		}
		build.names = names;
		build.initializationClasses = initializationClasses;
		compiler.modules.CodeIdentityTable.refresh(context, names, build.rollbackModules);
		if (context.options.keepSession || context.livePatching || context.options.checkReuse)
			for (name in names) {
				var state = modules.get(name);
				if (state != null && state.ast != null && state.outline == null)
					state.outline = compiler.modules.ModuleOutline.of(state);
			}
		build.frontendGraphDoneAt = now();
		build.allocationAfterGraph = AllocationMeter.sample();
	}

	/**
	 * Resolves again, from their kept syntax trees, the dependencies of the modules whose resolution read the name of a module that
	 * has since entered or left the program: one looked for and not found, a package listed, or a dependency found
	 * (`ModuleState.resolutionReads`). An unchanged module that names `Extra` through `import Util` depends on a module `Extra` once
	 * one appears, as a fresh build finds. Nothing is walked in a build where no module came or went.
	 */
	static function resolveAgainAfterModuleSetChanges(build:FrontendBuild):Void {
		var context = build.context, session = context.state, changes = session.moduleSetChanges;
		if (changes.length == 0)
			return;
		session.moduleSetChanges = [];
		var changed:Map<String, Bool> = [], keys:Map<Int, Bool> = [];
		for (name in changes) {
			changed.set(name, true);
			keys.set(ModuleAnalyzer.resolutionReadKey(name), true);
			keys.set(ModuleAnalyzer.resolutionReadKey(QualifiedName.parentOrEmpty(name) + ".*"),
				true);
		}
		var modules = session.modules;
		for (name in sortedModuleNames(modules)) {
			var state = modules.get(name);
			if (state == null || (state.ast == null && state.outline == null) || !readsAny(state, changed, keys))
				continue;
			var writable = session.writableState(name, build.rollbackModules);
			if (writable.ast == null) {
				writable.outline = null;
				writable.dependencies = [];
				writable.resolutionReads = [];
			} else {
				context.moduleAnalyzer.resolveAgain(writable);
				writable.outline = compiler.modules.ModuleOutline.of(writable);
			}
		}
	}

	static function readsAny(state:ModuleState, names:Map<String, Bool>, keys:Map<Int, Bool>):Bool {
		for (key in state.resolutionReads)
			if (keys.exists(key))
				return true;
		for (name in state.dependencies)
			if (names.exists(name))
				return true;
		return false;
	}

	/** Haxe's type order: modules by path, each module's classes as it declares them (`StaticInitializationOrder`). */
	static function initializationOrder(names:Array<String>, classes:Map<String, Array<String>>):Array<String> {
		var ordered = names.copy(), result:Array<String> = [];
		ordered.sort(compiler.ir.pipeline.StaticInitializationOrder.compareModules);
		for (name in ordered)
			for (path in classes.get(name) ?? [])
				result.push(path);
		return result;
	}

	/** The classes module `name` declares, by path, in order. */
	static function classesOf(modules:Map<String, ModuleState>, name:String):Array<String> {
		var state = modules.get(name);
		if (state != null && state.ast == null && state.outline != null)
			return state.outline.classes;
		var ast = state.parsedAst();
		return [
			for (classDecl in ast.classes)
				ModuleCanonicalizer.typePath(name, ast.packageName, classDecl.name, classDecl.visibility)
		];
	}

	/**
	 * Restores `state`'s dependencies and outline from `StoredModules` without parsing when its source matches, no newly added
	 * module invalidates its `resolutionReads`, and every dependency it names still exists.
	 */
	static function tryRestoreOutline(build:FrontendBuild, state:ModuleState, addedNames:Null<Map<String, Bool>>,
			addedKeys:Null<Map<Int, Bool>>):Null<ModuleState> {
		if (state.outline != null)
			return state;
		var context = build.context;
		var outline = context.state.storedModules.restoreOutline(state);
		if (outline == null)
			return null;
		if (addedNames != null && addedKeys != null && outlineReadsAny(outline, addedNames, addedKeys))
			return null;
		var modules = context.state.modules;
		for (dependency in outline.dependencies)
			if (!modules.exists(dependency)) {
				context.moduleAnalyzer.loadSourceModuleDependency(dependency);
				if (!modules.exists(dependency))
					return null;
			}
		var writable = context.state.writableState(state.name, build.rollbackModules);
		writable.outline = outline;
		writable.dependencies = outline.dependencies.copy();
		writable.resolutionReads = outline.resolutionReads.copy();
		return writable;
	}

	static function outlineReadsAny(outline:compiler.modules.ModuleOutline, names:Map<String, Bool>,
			keys:Map<Int, Bool>):Bool {
		for (key in outline.resolutionReads)
			if (keys.exists(key))
				return true;
		for (name in outline.dependencies)
			if (names.exists(name))
				return true;
		return false;
	}

	/** Parses a module the graph reached without a syntax tree and records its type dependencies, timing each. */
	static function parseReached(build:FrontendBuild, name:String):ModuleState {
		var context = build.context;
		var phaseStarted = now();
		var state = context.state.writableState(name, build.rollbackModules);
		var hasRestoredOutline = state.outline != null && !context.options.checkReuse;
		var restoredDeps = hasRestoredOutline ? state.dependencies : null;
		var restoredReads = hasRestoredOutline ? state.resolutionReads : null;
		context.parse(state);
		build.graphParseMs += now() - phaseStarted;
		if (hasRestoredOutline && restoredDeps != null && restoredReads != null) {
			state.dependencies = restoredDeps;
			state.resolutionReads = restoredReads;
		} else {
			phaseStarted = now();
			context.moduleAnalyzer.addTypeDependencies(state);
			build.graphDependencyMs += now() - phaseStarted;
			if (context.options.keepSession || context.livePatching || context.options.checkReuse)
				state.outline = compiler.modules.ModuleOutline.of(state);
		}
		if (state.lastGoodRevision == state.revision && state.lastGoodAst == null) {
			state.lastGoodTokens = state.tokens;
			state.lastGoodAst = state.ast;
			state.lastGoodSemanticModel = state.semanticModel;
		}
		return state;
	}

	/**
	 * Lazily parses reachable modules whose graph walk used a persisted `ModuleOutline` when `SemanticAssembly` needs their
	 * syntax trees for canonicalization, verifying restored outlines against fresh parses under `--check-reuse`.
	 */
	static function ensureParsedForAssembly(build:FrontendBuild, unparsed:Array<ModuleState>):Void {
		if (unparsed.length == 0)
			return;
		var context = build.context;
		var parseThreads = context.options.parseThreads > 1
			? context.options.parseThreads : compiler.ir.pipeline.IrFunctionStages.irThreads();
		if (parseThreads > 1 && unparsed.length >= 8)
			context.moduleAnalyzer.prefetchParses(unparsed, parseThreads);
		for (state in unparsed) {
			var restored = state.outline;
			var parsed = parseReached(build, state.name);
			if (context.options.checkReuse && restored != null) {
				var fresh = parsed.outline;
				if (fresh == null || !restored.same(fresh))
					throw new InternalError('--check-reuse: restored ModuleOutline for ${state.name} differs from fresh parse');
			}
		}
	}

	static function assembleSemantics(build:FrontendBuild):Void {
		build.semanticAssembly = SemanticAssembly.run(build.context, build.entryModule, build.token,
			build.rollbackModules,
			build.names, build.context.lowers, build.indexSemantics,
			unparsed -> ensureParsedForAssembly(build, unparsed));
		build.frontendDoneAt = now();
		build.allocationAfterSemantic = AllocationMeter.sample();
	}

	/**
	 * Semantic analysis (or the previous build's, with the new bodies, when no declaration changed) and typing of the selected
	 * functions. A compile error is recorded on the module it names before it propagates.
	 */
	static function typeProgram(build:FrontendBuild):Void {
		var context = build.context,
			names = build.names,
			semanticAssembly = build.semanticAssembly,
			canonicalProgram = semanticAssembly.canonicalProgram,
			selected = semanticAssembly.selected;
		build.allocationAfterAnalysis = build.allocationAfterSemantic;
		build.analysisDoneAt = build.frontendDoneAt;
		build.typingDoneAt = build.frontendDoneAt;
		build.allocationAfterProgramTyping = build.allocationAfterSemantic;
		build.runtimeDependencies = [];
		var toleratedFrom:Null<SemanticProgram> = null;
		if (semanticAssembly.settledFromStore == true) {
			typeSettledFromStore(build);
			return;
		}
		try {
			checkCancelled(build.token);
			var previousSemantic = context.state.semanticProgram;
			var canReuseSemantic = previousSemantic != null
				&& (previousSemantic.tolerated != null) == context.tolerateUnresolved
				&& context.state.declarationFacts.declarationsChangedAt <= context.state.semanticProgramAt
				&& sameDeclarations(previousSemantic.program, canonicalProgram);
			var semantic:SemanticProgram, leftOut = leftOutDeclarations(context, names);
			// Reused declarations are the same declarations, from the same modules, so what they left out is the same too.
			if (canReuseSemantic && previousSemantic != null) {
				semantic = previousSemantic.replaceBodies(canonicalProgram, selected);
				carryTolerated(context, semantic, selected);
			} else {
				semantic = SemanticProgram.analyze(canonicalProgram, leftOut, context.tolerateUnresolved);
				// The new index records again what the declarations name that there is not; the bodies that had a name there is
				// not are typed again with the selected ones, so what they still miss is recorded, and nothing else is kept.
				if (previousSemantic != null && context.tolerateUnresolved)
					reselectTolerating(previousSemantic, semantic, canonicalProgram, selected);
			}
			toleratedFrom = semantic;
			semantic.staticExtensions = semanticAssembly.staticExtensions;
			// What each unit typed now reads is recorded while it is typed, and published with it (`publishUnitReads`); a compile
			// that keeps no session records only the units it uses, as nothing invalidates by the rest.
			var reads = new compiler.semantic.DeclarationReads(context.state.declarationFacts,
				!context.options.keepSession && !context.options.checkReuse),
				typeUses:Map<String, compiler.types.typing.ProgramTypeUses> = [];
			build.reads = reads;
			semantic.declarations.bindReads(reads);
			semantic.declarations.bindSourcePackages(new compiler.SourcePackages(context.options.sourcePackages));
			build.allocationAfterAnalysis = AllocationMeter.sample();
			build.analysisDoneAt = now();
			semantic.declarations.tolerateUnresolvedReadOnly = false;
			semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
			var keptTyped:Null<compiler.types.TypedDeclarations> = canReuseSemantic
				? context.state.typedDeclarations : null;
			var unkeptSources:Null<Map<String, Bool>> = null;
			var nativeOrder:Null<Array<String>> = null;
			if (keptTyped == null && !context.tolerateUnresolved
				&& semanticAssembly.restoredDeclarationsValid == true && context.state.typedDeclarations != null
				&& !(context.options.checkReuse && Maps.isEmpty(semanticAssembly.invalidated))) {
				var assembled = assembleRestoredKeptDeclarations(build);
				keptTyped = assembled.declarations;
				unkeptSources = assembled.unkeptSources;
				nativeOrder = context.state.lastBuildNativeOrder;
			}
			var typedResult = try Typer.type(semantic, {
				selected: selected,
				externals: context.natives.signatures(),
				entryPoint: semanticAssembly.entryPoint,
				entrySpan: semanticAssembly.entrySpan,
				requireMain: build.lowerToIr || context.requireEntry,
				specializations: context.state.genericSpecializations,
				nativeAbiTarget: context.nativeLayoutTarget(),
				keptTyped: keptTyped,
				unkeptSources: unkeptSources,
				nativeOrder: nativeOrder,
				facts: semanticAssembly.facts,
				retained: retainedFromPrevious(context, names, selected, semanticAssembly.invalidated,
					semanticAssembly.owners, build.lowerToIr),
				kept: keptDeclarations(context, names, semanticAssembly.owners, typeUses),
				reverseTypingOrder: context.options.reverseTypingOrder,
				nullSafety: context.options.nullSafety,
				lambdaTrailingValues: context.options.lambdaTrailingValues,
				defaults: selectedDefaults(build),
				// The editor indexes the bodies checked alone, and lint reads them.
				keepCheckedBodies: build.indexSemantics
			}) catch (error:Dynamic) {
				semantic.declarations.bindTolerated(null, null);
				semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
				semantic.declarations.bindReads(null);
				throw error;
			};
			semantic.declarations.bindTolerated(null, null);
			semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
			build.allocationAfterProgramTyping = AllocationMeter.sample();
			build.typingDoneAt = now();
			var typedNew = typedResult.program;
			build.typedNew = typedNew;
			context.state.lastBuildAnonymousTypes = typedNew.anonymousTypes;
			if (context.options.checkReuse && Maps.isEmpty(semanticAssembly.invalidated)) {
				var freshDeclarations = compiler.types.TypedDeclarations.of(typedNew);
				for (name in names) {
					var state = context.state.modules.get(name);
					if (state == null)
						continue;
					var restored = state.typedDeclarations;
					if (restored == null)
						continue;
					var fresh = compiler.types.TypedDeclarations.ModuleTypedDeclarations.forModule(name, state.outline,
						freshDeclarations);
					if (fresh == null || !compiler.modules.StoredModules.sameModuleDeclarations(restored, fresh))
						throw new InternalError('--check-reuse: restored ModuleTypedDeclarations for $name differs from fresh typing');
				}
				if (context.state.typedDeclarations != null
					&& context.state.lastBuildModuleOrder.length == names.length) {
					var settledTyped = assembleSettledTypedProgram(build);
					function checkSet(label:String, expected:Array<String>, actual:Array<String>):Void {
						if (expected.length != actual.length) {
							var inActual:Map<String, Bool> = [for (n in actual) n => true],
								inExpected:Map<String, Bool> = [for (n in expected) n => true];
							var missing = [for (n in expected) if (!inActual.exists(n)) n],
								extra = [for (n in actual) if (!inExpected.exists(n)) n];
							throw new InternalError('--check-reuse: settled $label count ${actual.length} != ${expected.length} (missing: ${missing.slice(0, 5)}, extra: ${extra.slice(0, 5)})');
						}
						for (i in 0...expected.length)
							if (expected[i] != actual[i])
								throw new InternalError('--check-reuse: settled $label[$i] "${actual[i]}" != "${expected[i]}"');
					}
					checkSet("classes", [for (c in typedNew.classes) c.name],
						[for (c in settledTyped.classes) c.name]);
					checkSet("enums", [for (e in typedNew.enums) e.name], [for (e in settledTyped.enums) e.name]);
					checkSet("interfaces", [for (i in typedNew.interfaces) i.name],
						[for (i in settledTyped.interfaces) i.name]);
					checkSet("natives", [for (n in typedNew.natives) n.name],
						[for (n in settledTyped.natives) n.name]);
					var expectedAnon:Map<String, Bool> = [for (a in typedNew.anonymousTypes) a.name => true];
					for (name in names) {
						var state = context.state.modules.get(name);
						if (state != null && state.structures != null)
							for (entry in ModuleStructures.listed(state, semanticAssembly.owners))
								expectedAnon.set(entry.name, true);
					}
					var expectedAnonNames = [for (k in expectedAnon.keys()) k];
					expectedAnonNames.sort(Reflect.compare);
					checkSet("anonymousTypes", expectedAnonNames, [for (a in settledTyped.anonymousTypes) a.name]);
					var settledFacts = compiler.ir.pipeline.ProgramFacts.of(settledTyped),
						freshFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew),
						factsDiff = settledFacts.difference(freshFacts);
					if (factsDiff != null)
						throw new InternalError('--check-reuse: settled ProgramFacts differs in $factsDiff');
				}
			}
			build.nativeTypeDescriptors = typedNew.nativeTypeDescriptors;
			context.frontendTypedFunctions = typedNew.functions.length;
			var previousDeclarations = context.state.typedDeclarations,
				previousFacts = context.state.lastProgramFacts,
				programFacts:compiler.ir.pipeline.ProgramFacts;
			if (previousDeclarations != null && previousFacts != null
				&& previousFacts.holdsFor(previousDeclarations, typedNew)) {
				if (context.options.checkReuse) {
					var fresh = compiler.ir.pipeline.ProgramFacts.of(typedNew),
						diff = previousFacts.difference(fresh);
					if (diff != null)
						throw new InternalError('--check-reuse: reused ProgramFacts differs in $diff');
				}
				programFacts = previousFacts;
			} else
				programFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew);
			build.generator = new IrGenerator(programFacts, context.targetProfile());
			build.typerMetrics = typedResult.metrics;
			var runtimeDependencies = typedResult.runtimeDependencies;
			build.runtimeDependencies = runtimeDependencies;
			build.keyPathUses = typedResult.keyPathUses;
			build.typedUnits = typedResult.typedUnits;
			build.anonymousUnits = typedResult.anonymousUnits;
			if (context.options.keepSession)
				context.state.programTypeUses = typeUses;
			if (context.options.keepSession)
				for (specialization in typedResult.ownerSpecializations)
					context.state.ownerSpecializations.put(context.state.queries,
						IrSymbol.of(specialization.typed.name).id, specialization);
			build.inferredSignatures = typedResult.inferredSignatures;
			build.checkedBodies = typedResult.checkedBodies;
			checkTypedRuntimeDependencies(context, runtimeDependencies, names);
			context.state.semanticProgram = semantic;
			context.state.semanticProgramAt = context.state.declarationFacts.revision;
			semantic.declarations.bindReads(null);
			reportTolerated(build, toleratedFrom, names);
		} catch (error:CompileError) {
			reportTolerated(build, toleratedFrom, names);
			context.moduleAnalyzer.suggestImports(error.diagnostics);
			// Typing recovers from a failed body and goes on, so the error can carry one diagnostic per failed body: each goes to
			// the module of its file.
			for (diagnostic in error.diagnostics)
				for (name in names) {
					var state:compiler.modules.ModuleState = context.state.modules.get(name);
					if (state.source.path == diagnostic.span.file.path)
						context.state.writableState(name, build.rollbackModules).diagnostics.push(diagnostic);
				}
			if (build.indexSemantics && (error is TypingFailure)) {
				var failure:TypingFailure = cast error;
				indexRecoveredTyping(build, failure);
				for (module in build.reindexedModules.keys())
					failure.indexedModules.set(module, true);
			}
			throw error;
		}
	}

	static function assembleRestoredKeptDeclarations(build:FrontendBuild):{
		declarations:compiler.types.TypedDeclarations,
		unkeptSources:Map<String, Bool>
	} {
		var context = build.context,
			names = build.names,
			stored = context.state.typedDeclarations,
			classes:Array<compiler.types.TypedAst.TypedClass> = [],
			enums:Array<compiler.types.TypedAst.TypedEnum> = [],
			interfaces:Array<compiler.types.TypedAst.TypedInterface> = [],
			natives:Array<compiler.types.TypedAst.TypedNative> = [],
			unkeptSources:Map<String, Bool> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var decls = state.lastGoodRevision == state.revision ? state.typedDeclarations : null;
			if (decls == null) {
				unkeptSources.set(state.source.path, true);
				continue;
			}
			for (entry in decls.classes)
				classes.push(entry);
			for (entry in decls.enums)
				enums.push(entry);
			for (entry in decls.interfaces)
				interfaces.push(entry);
			for (entry in decls.natives)
				natives.push(entry);
		}
		if (context.state.lastBuildNativeOrder.length > 0 && natives.length > 0) {
			var byName:Map<String, compiler.types.TypedAst.TypedNative> = [for (n in natives) n.name => n];
			var ordered:Array<compiler.types.TypedAst.TypedNative> = [];
			for (nName in context.state.lastBuildNativeOrder) {
				var found = byName.get(nName);
				if (found != null) {
					ordered.push(found);
					byName.remove(nName);
				}
			}
			for (n in natives)
				if (byName.exists(n.name))
					ordered.push(n);
			natives = ordered;
		}
		return {
			declarations: new compiler.types.TypedDeclarations(classes, enums, interfaces, natives,
				stored == null ? [] : stored.genericOwnerAliases),
			unkeptSources: unkeptSources
		};
	}

	static function assembleSettledTypedProgram(build:FrontendBuild):TypedProgram {
		var context = build.context,
			names = build.names,
			stored = context.state.typedDeclarations;
		if (stored == null)
			throw new InternalError("settledFromStore requires restored TypedDeclarations");
		var classes:Array<compiler.types.TypedAst.TypedClass> = [],
			enums:Array<compiler.types.TypedAst.TypedEnum> = [],
			interfaces:Array<compiler.types.TypedAst.TypedInterface> = [],
			natives:Array<compiler.types.TypedAst.TypedNative> = [];
		for (name in names) {
			var state = context.state.modules.get(name),
				decls = state == null ? null : state.typedDeclarations;
			if (decls == null)
				continue;
			for (entry in decls.classes)
				classes.push(entry);
			for (entry in decls.enums)
				enums.push(entry);
			for (entry in decls.interfaces)
				interfaces.push(entry);
			for (entry in decls.natives)
				natives.push(entry);
		}
		for (entry in stored.classes)
			classes.push(entry);
		for (entry in stored.enums)
			enums.push(entry);
		if (context.state.lastBuildNativeOrder.length > 0 && natives.length > 0) {
			var byName:Map<String, compiler.types.TypedAst.TypedNative> = [for (n in natives) n.name => n];
			var ordered:Array<compiler.types.TypedAst.TypedNative> = [];
			for (nName in context.state.lastBuildNativeOrder) {
				var found = byName.get(nName);
				if (found != null) {
					ordered.push(found);
					byName.remove(nName);
				}
			}
			for (n in natives)
				if (byName.exists(n.name))
					ordered.push(n);
			natives = ordered;
		}
		var anonymousByName:Map<String, compiler.types.TypedAst.TypedAnonymous> = [];
		for (entry in context.state.lastBuildAnonymousTypes)
			anonymousByName.set(entry.name, entry);
		var owners = build.semanticAssembly.owners;
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.structures != null)
				for (entry in ModuleStructures.listed(state, owners))
					if (!anonymousByName.exists(entry.name))
						anonymousByName.set(entry.name, entry);
		}
		var anonymousNames = [for (key in anonymousByName.keys()) key];
		anonymousNames.sort(Reflect.compare);
		var anonymousTypes = [for (key in anonymousNames) anonymousByName.get(key)];
		return {
			nativeAbiTarget: context.nativeLayoutTarget(),
			genericOwnerAliases: stored.genericOwnerAliases,
			nativeTypeDescriptors: [],
			enums: enums,
			interfaces: interfaces,
			classes: classes,
			functions: [],
			closurePlan: {storage: [], environments: []},
			anonymousTypes: anonymousTypes,
			natives: natives,
			unboundLocals: [],
			nonExceptionThrows: [],
			lambdaTrailingValues: []
		};
	}

	/**
	 * Assembles `build.typedNew` and `build.generator` directly from persisted `ModuleTypedDeclarations` and
	 * `StoredDeclarations` when `SemanticAssembly` determined every module is settled unchanged from the query store
	 * (ADR 0025, F5.2): skips `SemanticProgram.analyze` and `Typer.type` with zero parsed modules.
	 */
	static function typeSettledFromStore(build:FrontendBuild):Void {
		var context = build.context;
		var typedNew = assembleSettledTypedProgram(build);
		build.typedNew = typedNew;
		build.nativeTypeDescriptors = [];
		context.frontendTypedFunctions = 0;
		var programFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew);
		build.generator = new IrGenerator(programFacts, context.targetProfile());
		build.typerMetrics = {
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
		build.runtimeDependencies = [];
		build.keyPathUses = [];
		build.typedUnits = [];
		build.anonymousUnits = [];
		build.inferredSignatures = [];
		build.checkedBodies = [];
		build.allocationAfterAnalysis = AllocationMeter.sample();
		build.analysisDoneAt = now();
		build.allocationAfterProgramTyping = build.allocationAfterAnalysis;
		build.typingDoneAt = build.analysisDoneAt;
	}

	/**
	 * Gives each module of `names` the unknown types its declarations named that an editor's analysis typed as `Dynamic`
	 * (`DeclarationIndex.tolerated`), once: the analysis goes on, and they are its diagnostics.
	 */
	static function reportTolerated(build:FrontendBuild, semantic:Null<SemanticProgram>, names:Array<String>):Void {
		var tolerated = semantic == null ? null : semantic.tolerated;
		if (tolerated == null || tolerated.length == 0)
			return;
		var context = build.context;
		var reported:Array<compiler.core.Diagnostic> = [];
		for (name in names) {
			var state:compiler.modules.ModuleState = context.state.modules.get(name);
			if (state == null)
				continue;
			for (diagnostic in tolerated)
				if (diagnostic.span.file.origin == state.source) {
					var writable = context.state.writableState(name, build.rollbackModules), known = false;
					for (existing in writable.diagnostics)
						if (existing.message == diagnostic.message && existing.span.start == diagnostic.span.start)
							known = true;
					if (!known) {
						writable.diagnostics.push(diagnostic);
						reported.push(diagnostic);
					}
				}
		}
		if (reported.length > 0)
			context.moduleAnalyzer.suggestImports(reported);
	}

	/**
		Before an analysis types the `selected` bodies again over the kept declarations: what an earlier typing tolerated in one
		of them goes (typing it again records what is still unknown there), and the rest are moved to their module's current text,
		found as the body is (by its line's text, nearest where it was), so no older text is kept.
	**/
	static function carryTolerated(context:CompilationContext, semantic:SemanticProgram,
			selected:Map<String, Bool>):Void {
		var tolerated = semantic.tolerated, functions = semantic.toleratedIn;
		if (tolerated == null || functions == null || tolerated.length == 0)
			return;
		var byPath:Map<String, compiler.core.Source.SourceFile> = [];
		for (state in context.state.modules)
			byPath.set(state.source.path, state.source);
		var selectedOwners:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var dot = name.indexOf(".");
			while (dot >= 0) {
				selectedOwners.set(name.substr(0, dot), true);
				dot = name.indexOf(".", dot + 1);
			}
		}
		var lineCache:Array<SourceLineIndex> = [],
			index = tolerated.length;
		while (index-- > 0) {
			var fn = functions[index],
				diagnostic = tolerated[index],
				current = byPath.get(diagnostic.span.file.path),
				drop = current == null;
			if (!drop && fn != null) {
				if (selected.exists(fn))
					drop = true;
				else {
					var initOwner = compiler.semantic.InitializerUnit.ownerClass(fn);
					if (initOwner != null) {
						var classDecl = semantic.declarations.classes.header(initOwner);
						if (classDecl == null || selectedOwners.exists(initOwner)
							|| diagnostic.span.file.origin != current
							|| (classDecl.typeParameters.length > 0 && hasInferredField(classDecl)))
							drop = true;
					}
				}
			}
			var moved = drop || current == null ? null : relocated(diagnostic, current, lineCache);
			if (moved == null) {
				tolerated.splice(index, 1);
				functions.splice(index, 1);
			} else
				tolerated[index] = moved;
		}
	}

	/** Matches `ProgramTyper.hasInferredField`: only cached generic classes with inferred fields are refreshed. */
	static function hasInferredField(declaration:compiler.syntax.Ast.AstClass):Bool {
		for (field in declaration.fields)
			if (field.type == null && !field.isInline)
				return true;
		return false;
	}

	static function reselectTolerating(previous:SemanticProgram, semantic:SemanticProgram, program:AstProgram,
			selected:Map<String, Bool>):Void {
		var functions = previous.toleratedIn;
		if (functions == null)
			return;
		var moduleFunctions:Null<Map<String, Bool>> = null;
		for (fn in functions)
			if (fn != null && !selected.exists(fn)) {
				var initOwner = compiler.semantic.InitializerUnit.ownerClass(fn);
				if (initOwner != null) {
					var constructor = initOwner + ".new";
					if (semantic.methodInfo.exists(constructor))
						selected.set(constructor, true);
					continue;
				}
				if (semantic.methodInfo.exists(fn)) {
					selected.set(fn, true);
					continue;
				}
				if (moduleFunctions == null)
					moduleFunctions = [for (declared in program.functions) declared.name => true];
				// A function renamed or removed since has nothing to type again.
				if (moduleFunctions.exists(fn))
					selected.set(fn, true);
			}
	}

	/** Releases a placeholder module `ModuleReachability` dropped, as `Compiler.remove` releases a module. */
	static function releasePlaceholder(context:CompilationContext, placeholder:compiler.modules.ModuleState):Void {
		context.state.removedModules.set(placeholder.name, placeholder);
		context.state.declarationOwners.release(placeholder.name);
	}

	static function buildLineIndex(file:compiler.core.Source.SourceFile):SourceLineIndex {
		var bytes = file.bytes,
			length = bytes.length,
			starts:Array<Int> = [],
			ends:Array<Int> = [],
			texts:Array<String> = [],
			byText:Map<String, Array<Int>> = [],
			start = 0;
		while (start <= length) {
			var end = start;
			while (end < length && bytes.get(end) != 10)
				end++;
			var text = bytes.getString(start, end - start);
			starts.push(start);
			ends.push(end);
			texts.push(text);
			var group = byText.get(text);
			if (group == null) {
				group = [];
				byText.set(text, group);
			}
			group.push(start);
			if (end == length)
				break;
			start = end + 1;
		}
		return {
			file: file,
			starts: starts,
			ends: ends,
			texts: texts,
			byText: byText
		};
	}

	static function lineIndexFor(file:compiler.core.Source.SourceFile,
			cache:Array<SourceLineIndex>):SourceLineIndex {
		for (entry in cache)
			if (entry.file == file)
				return entry;
		var built = buildLineIndex(file);
		cache.push(built);
		return built;
	}

	static function findLineRow(starts:Array<Int>, offset:Int):Int {
		var low = 0, high = starts.length - 1;
		while (low < high) {
			var mid = low + ((high - low + 1) >> 1);
			if (starts[mid] <= offset)
				low = mid;
			else
				high = mid - 1;
		}
		return low;
	}

	static function matchingMultiLines(bytes:haxe.io.Bytes, candidates:Null<Array<Int>>, line:haxe.io.Bytes,
			lineStart:Int, length:Int):Array<Int> {
		var result:Array<Int> = [];
		if (candidates == null)
			return result;
		for (start in candidates)
			if (start + length <= bytes.length
				&& (start + length == bytes.length || bytes.get(start + length) == 10)
				&& sameBytes(bytes, start, line, lineStart, length))
				result.push(start);
		return result;
	}

	static function sameBytes(left:haxe.io.Bytes, leftStart:Int, right:haxe.io.Bytes, rightStart:Int, length:Int):Bool {
		for (offset in 0...length)
			if (left.get(leftStart + offset) != right.get(rightStart + offset))
				return false;
		return true;
	}

	static function relocated(diagnostic:compiler.core.Diagnostic, current:compiler.core.Source.SourceFile,
			cache:Array<SourceLineIndex>):Null<compiler.core.Diagnostic> {
		var span = diagnostic.span, old = span.file;
		if (old == current)
			return diagnostic;
		var oldIndex = lineIndexFor(old, cache),
			currentIndex = lineIndexFor(current, cache),
			row = findLineRow(oldIndex.starts, span.start),
			lineStart = oldIndex.starts[row],
			lineEnd = oldIndex.ends[row],
			oldLines:Null<Array<Int>>,
			lines:Null<Array<Int>>;
		// The line is found again among the lines written the same: the same one of them when there are as many, else the
		// nearest.
		if (span.end <= lineEnd) {
			var text = oldIndex.texts[row];
			oldLines = oldIndex.byText.get(text);
			lines = currentIndex.byText.get(text);
		} else {
			var endRow = findLineRow(oldIndex.starts, span.end),
				spanLineEnd = oldIndex.ends[endRow],
				spanLength = spanLineEnd - lineStart,
				firstText = oldIndex.texts[row];
			oldLines = matchingMultiLines(old.bytes, oldIndex.byText.get(firstText), old.bytes, lineStart, spanLength);
			lines = matchingMultiLines(current.bytes, currentIndex.byText.get(firstText), old.bytes, lineStart,
				spanLength);
		}
		if (lines == null || lines.length == 0)
			return null;
		var best = -1;
		if (oldLines != null && lines.length == oldLines.length) {
			var position = oldLines.indexOf(lineStart);
			best = position >= 0 ? lines[position] : -1;
		}
		if (best < 0)
			for (start in lines)
				if (best < 0 || Math.abs(start - lineStart) < Math.abs(best - lineStart))
					best = start;
		var shift = best - lineStart,
			moved = new compiler.core.Diagnostic(diagnostic.code, diagnostic.message,
				current.span(span.start + shift, span.end + shift),
				diagnostic.severity, diagnostic.fixes, diagnostic.unresolvedName);
		for (note in diagnostic.notes)
			moved.notes.push(note);
		return moved;
	}

	/**
	 * After a typing that recovered from failed bodies, the selected modules get new semantic models with the bodies that typed
	 * indexed, as a successful build would index them, and the bodies that failed indexed from their syntax: an editor then has the
	 * types the typer found everywhere but in a failed body. The build still fails; the models are only what the editor reads.
	 */
	static function indexRecoveredTyping(build:FrontendBuild, failure:TypingFailure):Void {
		rebuildSemanticIndex(build, failure.inferredFieldTypes);
		var typed = failure.typed,
			context = build.context,
			owners = build.semanticAssembly.owners,
			typedByName = [for (fn in typed) fn.name => fn],
			indexedBodies = context.indexedBodyModules,
			indexedSpans:Map<String, Map<Int, Bool>> = [];
		for (fn in typed) {
			var module = recoveredFunctionModule(fn, owners, typedByName, 0);
			if (module == null || !build.reindexedModules.exists(module))
				continue;
			var state = context.state.modules.get(module),
				model = state == null ? null : state.semanticModel;
			if (model == null)
				continue;
			if (indexedBodies == null || indexedBodies.exists(module)) {
				model.index.indexTypedFunction(fn, context.state.semanticWorkspace.resolveSymbolId,
					context.state.semanticWorkspace.resolveEnumCaseId, build.token);
				var spans = indexedSpans.get(module);
				if (spans == null) {
					spans = [];
					indexedSpans.set(module, spans);
				}
				spans.set(fn.span.start, true);
			} else
				model.index.indexTypedSignature(fn, context.state.semanticWorkspace.resolveSymbolId);
		}
		indexCheckedBodies(build, failure.checkedBodies);
		for (module in build.reindexedModules.keys()) {
			if (indexedBodies != null && !indexedBodies.exists(module))
				continue;
			var state = context.state.modules.get(module),
				model = state == null ? null : state.semanticModel;
			if (model != null && state != null) {
				var spans = indexedSpans.get(module);
				model.index.indexRecoveredSyntax(state.parsedAst(), spans == null ? [] : spans);
			}
		}
		// The unannotated declarations that typed keep the types the table gave them, beside the error.
		for (key => signature in failure.inferredSignatures) {
			var module = owners.get(key);
			if (module != null && build.reindexedModules.exists(module))
				recordInferredSignature(context, module, key, signature);
		}
		var models = modelsByClass(context, build.reindexedModules);
		for (key => type in failure.inferredFieldTypes) {
			var owning = models.get(compiler.core.QualifiedName.parentOrEmpty(key));
			if (owning != null)
				for (model in owning)
					model.index.recordInferredField(key, type);
		}
	}

	static function recordInferredSignature(context:CompilationContext, module:String, key:String,
			signature:compiler.types.DeclarationTypes.InferredSignature):Void {
		var state = context.state.modules.get(module),
			model = state == null ? null : state.semanticModel;
		if (model != null)
			model.index.recordInferredSignature(key, signature);
	}

	/** The module of a function a failed typing made, as `resolveFunctionModule` finds it, or null when its origin is not known. */
	static function recoveredFunctionModule(fn:compiler.types.TypedAst.TypedFunction, owners:Map<String, String>,
			typedByName:Map<String, compiler.types.TypedAst.TypedFunction>, depth:Int):Null<String> {
		if (owners.exists(fn.name))
			return owners.get(fn.name);
		var origin = fn.origin;
		if (origin == null || depth > 64)
			return null;
		if (owners.exists(origin))
			return owners.get(origin);
		var initializer = initializerModule(origin, owners);
		if (initializer != null)
			return initializer;
		var parent = typedByName.get(origin);
		return parent == null ? null : recoveredFunctionModule(parent, owners, typedByName, depth + 1);
	}

	/** The types typing gave the unannotated fields of the typed program, by key. */
	static function typedFieldTypes(build:FrontendBuild):Map<String, CompilerType> {
		var inferred = build.semanticAssembly.inferredDeclarations, result:Map<String, CompilerType> = [];
		for (classDecl in build.typed().classes)
			for (field in classDecl.fields)
				if (inferred.exists(classDecl.name + "." + field.name))
					result.set(classDecl.name + "." + field.name, field.type);
		return result;
	}

	/**
	 * New semantic models for the modules whose functions were selected, and for those whose model shows an unannotated field with
	 * another type than `fieldTypes` (the types typing gave, by key), with their type references indexed.
	 */
	static function rebuildSemanticIndex(build:FrontendBuild, fieldTypes:Null<Map<String, CompilerType>>):Void {
		if (!build.indexSemantics) {
			build.reindexedModules = [];
			build.allocationAfterIndexRebuild = AllocationMeter.sample();
			return;
		}
		var context = build.context;
		var reindexedModules = indexedModules(build);
		if (build.indexSemantics && fieldTypes != null) {
			var classModules:Map<String, String> = [];
			for (name in build.names) {
				var state = context.state.modules.get(name), ast = state == null ? null : state.ast;
				if (ast != null)
					for (classDecl in ast.classes)
						classModules.set(ModuleCanonicalizer.typePath(name, ast.packageName, classDecl.name,
							classDecl.visibility), name);
			}
			for (key => type in fieldTypes) {
				var module = classModules.get(compiler.core.QualifiedName.parentOrEmpty(key));
				if (module == null || reindexedModules.exists(module))
					continue;
				var state = context.state.modules.get(module),
					model = state == null ? null : state.semanticModel,
					shown = model == null ? null : model.index.inferredFieldTypes.get(key);
				if (shown == null || SemanticSignature.type(shown) != SemanticSignature.type(type))
					reindexedModules.set(module, true);
			}
		}
		build.reindexedModules = reindexedModules;
		if (build.indexSemantics) {
			for (module in reindexedModules.keys()) {
				var state = context.state.writableState(module, build.rollbackModules);
				state.semanticModel = new compiler.semantic.SemanticModel(state.parsedAst(), state.source, state.name,
					state.revision, state.keptTokens());
				state.unindexedBodies.clear();
			}
			context.state.semanticWorkspace.invalidateResolutionCache();
			for (module in reindexedModules.keys()) {
				var state = context.state.modules.get(module);
				if (state != null) {
					var model = state.semanticModel;
					if (model != null)
						model.index.indexTypeReferences(context.state.semanticWorkspace.resolveTypeSymbolId,
							build.token);
				}
			}
		}
		build.allocationAfterIndexRebuild = AllocationMeter.sample();
	}

	/**
	 * The modules whose semantic models this build rebuilds before typing tells it of more (`rebuildSemanticIndex`): those that own
	 * a function or an interface default it selects; in a build that indexes semantics, also the program's own (not package code)
	 * whose snapshot is stale (`SemanticAssemblyResult.staleModules`), which may declare only types.
	 */
	static function indexedModules(build:FrontendBuild):Map<String, Bool> {
		var assembly = build.semanticAssembly, owners = assembly.owners, modules:Map<String, Bool> = [];
		for (name in assembly.selected.keys()) {
			var module = owners.get(name) ?? assembly.defaultUnits.get(name);
			if (module != null)
				modules.set(module, true);
		}
		if (build.indexSemantics)
			for (module in assembly.staleModules.keys()) {
				var state = build.context.state.modules.get(module);
				if (state != null && !state.packageCode)
					modules.set(module, true);
			}
		return modules;
	}

	/**
	 * The interface defaults this build selects (`SemanticAssemblyResult.defaultUnits`), from its own declarations of them: a program
	 * kept from the last build (`SemanticProgram.replaceBodies`) keeps the bodies its interfaces had.
	 */
	static function selectedDefaults(build:FrontendBuild):Array<compiler.types.typing.ProgramTyper.SelectedDefault> {
		var assembly = build.semanticAssembly, result:Array<compiler.types.typing.ProgramTyper.SelectedDefault> = [];
		for (declaration in assembly.canonicalProgram.interfaces)
			for (method in declaration.methods)
				if (method.isDefault == true && assembly.selected.exists(declaration.name + "." + method.name))
					result.push({contract: declaration, method: method});
		return result;
	}

	/**
	 * What `publishObjects` leaves for the rest of the frontend, without the objects, for an analysis-only session
	 * (`Compiler.analysisOnly`): nothing it analyses reads them, and making and keeping them was most of a language server's peak
	 * (`SessionState.irObjects`, 460 MB of 1.16 GB live with six of Exosuit's files open).
	 */
	static function skipObjects(build:FrontendBuild):Void {
		var typedNew = build.typed();
		build.retyped = [];
		build.regenerated = [];
		build.currentSpecializedOwners = [
			for (classDecl in typedNew.classes)
				if (classDecl.specializationOrigin != null) classDecl.name => true
		];
		build.declaredObjects = [];
		build.objectInputs = null;
		build.closureObjects = [];
		build.canonicalObjects = [];
		build.allocationAfterObjects = AllocationMeter.sample();
	}

	/**
	 * The objects of the typed program: those of its classes and structures, each made again only when what it is made from changed
	 * (`KeptObject`) and otherwise the one the session keeps, with each structure's printer; and those its typing made for closures.
	 * Also the generator that lowers against them.
	 */
	static function publishObjects(build:FrontendBuild):Void {
		var context = build.context,
			state = context.state,
			kept = state.irObjects,
			typedNew = build.typed(),
			generator = build.generator,
			prints = printsStructures(context),
			abiTarget = typedNew.nativeAbiTarget;
		build.retyped = [];
		build.regenerated = [];
		build.currentSpecializedOwners = [
			for (classDecl in typedNew.classes)
				if (classDecl.specializationOrigin != null) classDecl.name => true
		];
		var semantic = state.semanticProgram;
		if (semantic == null && build.semanticAssembly.settledFromStore != true)
			throw new InternalError("the objects are made before the program is typed");
		// A kept object takes this build's inputs, so last build's go with it.
		var inputs = new ObjectInputs(semantic == null ? null : semantic.declarations, typedNew.genericOwnerAliases,
			abiTarget, prints);
		build.objectInputs = inputs;
		var declaredObjects:Array<IrObject> = [],
			classesByName:Null<Map<String, compiler.types.TypedAst.TypedClass>> = null;
		for (classDecl in typedNew.classes)
			if (!classDecl.isNativeValue) {
				var key = IrSymbol.of(classDecl.name).id, entry = kept.kept(key);
				if (entry != null && entry.declaration == classDecl && inputs.holds(entry.inputs))
					keepAgain(state, key, entry, inputs);
				else {
					if (classesByName == null)
						classesByName = IrProgramAssembler.classesByName(typedNew);
					entry = keepObject(state, key,
						IrProgramAssembler.classObject(generator, classDecl, classesByName, abiTarget), classDecl,
						inputs);
				}
				declaredObjects.push(entry.object);
			}
		for (anonymous in typedNew.anonymousTypes)
			declaredObjects.push(structureObject(state, generator, anonymous, inputs));
		// A closure's objects are kept with the function that made them (`keepMadeObjects`).
		var closureObjects:Map<String, IrObject> = [], typedObjects = declaredObjects.copy();
		for (object in IrProgramAssembler.closureObjectsFrom(generator, typedNew.closurePlan)) {
			closureObjects.set(object.name, object);
			typedObjects.push(object);
		}
		if (context.options.checkReuse)
			for (object in IrProgramAssembler.objectsFrom(generator, typedNew, null, false, prints)) {
				if (closureObjects.exists(object.name))
					continue;
				var entry = kept.kept(IrSymbol.of(object.name).id);
				if (entry == null || !compiler.ir.model.IrDeclarationEquality.sameObject(entry.object, object))
					throw new InternalError('the object kept for "${object.name}" is not the one its declaration makes');
			}
		build.declaredObjects = declaredObjects;
		build.closureObjects = closureObjects;
		if (prints)
			for (anonymous in typedNew.anonymousTypes)
				structurePrinter(build, generator, anonymous);
		var canonicalAbi = compiler.ir.passes.enums.IrInlineEnumLayout.CANONICAL_ABI,
			canonicalObjects:Map<String, IrObject> = [];
		if (abiTarget == canonicalAbi) {
			for (object in declaredObjects)
				if (object.isValue && object.nativeLayout != null)
					canonicalObjects.set(object.name, object);
		} else {
			var sameLayout:Map<String, Bool> = [
				for (classDecl in typedNew.classes)
					if (classDecl.isValue
					&& IrProgramAssembler.matchesCanonicalLayout(classDecl, abiTarget))
					classDecl.name => true
			];
			for (object in declaredObjects)
				if (object.isValue && object.nativeLayout != null && sameLayout.exists(object.name))
					canonicalObjects.set(object.name, {
						name: object.name,
						isValue: object.isValue,
						base: object.base,
						interfaces: object.interfaces,
						fields: object.fields,
						methods: object.methods,
						nativeLayout: {
							target: canonicalAbi,
							size: object.nativeLayout.size,
							alignment: object.nativeLayout.alignment
						}
					});
			for (object in IrProgramAssembler.objectsFrom(generator, typedNew, canonicalAbi, true))
				canonicalObjects.set(object.name, object);
		}
		build.canonicalObjects = canonicalObjects;
		build.generator = generator.withObjects(typedObjects);
		build.allocationAfterObjects = AllocationMeter.sample();
	}

	/**
	 * Keeps `object`, made from `declaration` under `inputs`, as the session's object of `key`: one made again the same is the one
	 * the program had, which now holds for what this one was made from.
	 */
	static function keepObject(state:SessionState, key:Int, object:IrObject,
			declaration:Null<compiler.types.TypedAst.TypedClass>, inputs:ObjectInputs):KeptObject {
		var entry = state.irObjects.put(state.queries, key, new KeptObject(object, declaration, inputs));
		entry.declaration = declaration;
		entry.inputs = inputs;
		return entry;
	}

	/** Keeps `entry`, which holds under `inputs`, as the session's object of `key` in this build. */
	static inline function keepAgain(state:SessionState, key:Int, entry:KeptObject, inputs:ObjectInputs):Void {
		entry.inputs = inputs;
		state.irObjects.put(state.queries, key, entry);
	}

	/**
	 * The object of structure `anonymous`, kept by the session: last build's while it holds under `inputs` and has the structure's
	 * field order, which its name does not tell (a structure's name is made from its fields' names and types).
	 */
	static function structureObject(state:SessionState, generator:IrGenerator,
			anonymous:compiler.types.TypedAst.TypedAnonymous, inputs:ObjectInputs):IrObject {
		var key = IrSymbol.of(anonymous.name).id, entry = state.irObjects.kept(key);
		if (entry != null && entry.declaration == null && inputs.holds(entry.inputs)
			&& sameFieldOrder(entry.object, anonymous))
			keepAgain(state, key, entry, inputs);
		else
			entry = keepObject(state, key,
				IrProgramAssembler.structureObject(generator, anonymous, inputs.printsStructures, inputs.abiTarget),
				null,
				inputs);
		return entry.object;
	}

	/**
	 * The structures only units this build did not type met, given the units the prune kept: the program has each while a unit that
	 * met it stays, as a fresh build, which types every unit, lists them (`ModuleStructures.listed`). Makes their objects and
	 * printers beside the typed program's (`publishObjects`), and gives the generator their objects for the functions lowered from
	 * here on (`generatePendingIr`).
	 */
	static function publishKeptStructures(build:FrontendBuild):Void {
		var inputs = build.objectInputs;
		build.keptStructures = [];
		if (inputs == null || !build.context.options.keepSession)
			return;
		var state = build.context.state,
			typedNew = build.typed(),
			owners = build.semanticAssembly.owners,
			listed:Map<String, Bool> = [for (anonymous in typedNew.anonymousTypes) anonymous.name => true],
			kept:Array<compiler.types.TypedAst.TypedAnonymous> = [];
		for (module in build.names) {
			var moduleState = state.modules.get(module);
			if (moduleState != null && moduleState.structures != null)
				for (structure in ModuleStructures.listed(moduleState, owners))
					if (!listed.exists(structure.name)) {
						listed.set(structure.name, true);
						kept.push(structure);
					}
		}
		if (kept.length == 0)
			return;
		kept.sort((left, right) -> Reflect.compare(left.name, right.name));
		build.keptStructures = kept;
		// Objects and printers are made by a generator that has no objects yet, as `publishObjects` makes them.
		var generator = build.generator.withObjects([]),
			objects = [for (structure in kept) structureObject(state, generator, structure, inputs)];
		for (object in objects)
			build.declaredObjects.push(object);
		if (inputs.printsStructures)
			for (structure in kept)
				structurePrinter(build, generator, structure);
		build.generator = build.generator.withObjectsAdded(objects);
	}

	/** Whether `object` has the fields of structure `anonymous` in its order. */
	static function sameFieldOrder(object:IrObject, anonymous:compiler.types.TypedAst.TypedAnonymous):Bool {
		var fields = anonymous.fields;
		if (object.fields.length != fields.length)
			return false;
		for (index in 0...fields.length)
			if (object.fields[index].name != fields[index].name)
				return false;
		return true;
	}

	/**
	 * The printer of structure `anonymous` (`IrProgramAssembler.anonymousString`), a result in the session's database: it reads
	 * nothing of the structure but its object (its fields' names and lowered types, in order), so last build's is kept while the
	 * object is (`SessionState.irObjects`). A later build may take the object without typing the structure again, and its printer
	 * with it (`assembleTables`).
	 */
	static function structurePrinter(build:FrontendBuild, generator:IrGenerator,
			anonymous:compiler.types.TypedAst.TypedAnonymous):IrFunction {
		var state = build.context.state,
			queries = state.queries,
			generation = state.irGeneration,
			slot = generation.slotFor(IrSymbol.of(IrProgramAssembler.anonymousStringName(anonymous.name)).id),
			object = IrSymbol.of(anonymous.name).id;
		if (generation.current(queries, slot)) {
			if (queries.checkReuse) {
				generation.begin(queries, slot);
				state.irObjects.get(queries, object);
				generation.check(queries, slot, IrProgramAssembler.anonymousString(generator, anonymous));
			}
			return generation.value(slot);
		}
		generation.begin(queries, slot);
		state.irObjects.get(queries, object);
		return generation.end(queries, slot, IrProgramAssembler.anonymousString(generator, anonymous));
	}

	/** What `fn` references for the static initialization order, kept by the session while `fn` is the same. */
	static function staticReferencesOf(state:SessionState,
			fn:IrFunction):compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences
		return state.staticReferences.get(state.queries, generated(state, fn));

	/**
	 * The key of `fn` in the generation kind (`SessionState.irGeneration`), which holds `fn` or an equal function once this returns:
	 * a module's function is put, which costs a comparison of identity when the kind holds that very object, as it does unless an
	 * edit or a rollback replaced it.
	 */
	static inline function generated(state:SessionState, fn:IrFunction):Int {
		var key = fn.symbol.id;
		state.irGeneration.put(state.queries, key, fn);
		return key;
	}

	/**
	 * The boot function `name` made from `from` (`IrProgramAssembler.staticInitializersFrom`), a result in the session's database:
	 * last build's while it is made from the same typed fields (`SessionState.initializerInputs`), else made now.
	 */
	static function bootFunction(state:SessionState, name:String, from:Array<compiler.types.TypedAst.TypedField>,
			make:() -> IrFunction, settledFromStore:Bool = false):IrFunction {
		var queries = state.queries,
			generation = state.irGeneration,
			key = IrSymbol.of(name).id,
			slot = generation.slotFor(key);
		var storedInit = settledFromStore;
		if (!storedInit)
			for (field in from)
				if (field.initializer == null && field.hasStoredInitializer == true) {
					storedInit = true;
					break;
				}
		if (storedInit) {
			var kept = generation.kept(key);
			if (kept != null)
				return kept;
		}
		state.initializerInputs.put(queries, key, from);
		if (generation.current(queries, slot)) {
			if (queries.checkReuse) {
				generation.begin(queries, slot);
				state.initializerInputs.get(queries, key);
				generation.check(queries, slot, make());
			}
			return generation.value(slot);
		}
		generation.begin(queries, slot);
		state.initializerInputs.get(queries, key);
		return generation.end(queries, slot, make());
	}

	/**
	 * One-shot lowering path (`!keepSession && !indexSemantics && !checkReuse && !reverseTypingOrder && !compiledOnce`):
	 * lowers every typed function directly to IR in parallel waves, releasing each wave's `TypedStatement` trees immediately
	 * once lowered, and skips incremental unit/read/digest/prune bookkeeping that no subsequent build will ever read.
	 */
	static function publishFunctionsOneShot(build:FrontendBuild):Void {
		var token = build.token,
			typedNew = build.typed(),
			generator = build.generator,
			invalidated = build.semanticAssembly.invalidated,
			functions = typedNew.functions,
			count = functions.length,
			threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
		build.touchedModules = [];
		build.typedByName = [];
		var generatedIr:Array<IrFunction> = [];
		if (threads > 1 && count >= 64) {
			var workers:Array<IrGenerator> = [for (_ in 0...threads) generator.workerClone()],
				workersLock = new sys.thread.Mutex(),
				waveSize = 2048,
				offset = 0;
			while (offset < count) {
				var waveCount = count - offset < waveSize ? count - offset : waveSize;
				var waveStart = offset;
				var waveSlots:Array<Null<IrFunction>> = [];
				waveSlots.resize(waveCount);
				var nextWorker = 0;
				compiler.core.Parallel.forEachWith(waveCount, threads, () -> {
					workersLock.acquire();
					var worker = nextWorker < workers.length ? workers[nextWorker++] : generator.workerClone();
					workersLock.release();
					return worker;
				}, (index, worker) -> {
					checkCancelled(token);
					waveSlots[index] = worker.generateFunction(functions[waveStart + index]);
				});
				for (i in 0...waveCount) {
					var ir = waveSlots[i];
					if (ir != null)
						generatedIr.push(ir);
					var fn = functions[waveStart + i];
					compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
				}
				offset += waveCount;
			}
			for (worker in workers)
				worker.releaseScratch();
		} else {
			for (pos in 0...count) {
				checkCancelled(token);
				var fn = functions[pos];
				generatedIr.push(generator.generateFunction(fn));
				compiler.types.TypedAst.TypedAstTools.releaseBody(fn);
			}
		}
		var retyped = build.retyped;
		for (fn in functions) {
			var origin = fn.origin;
			if (invalidated.exists(fn.name) || origin != null && invalidated.exists(origin))
				retyped.push(fn.name);
		}
		generatedIr.sort((left, right) -> Reflect.compare(left.name, right.name));
		var hasDuplicate = false;
		for (i in 1...generatedIr.length)
			if (generatedIr[i].name == generatedIr[i - 1].name) {
				hasDuplicate = true;
				break;
			}
		var uniqueIr = generatedIr;
		if (hasDuplicate) {
			uniqueIr = [];
			for (ir in generatedIr) {
				if (uniqueIr.length > 0 && uniqueIr[uniqueIr.length - 1].name == ir.name)
					uniqueIr[uniqueIr.length - 1] = ir;
				else
					uniqueIr.push(ir);
			}
		}
		build.cached = uniqueIr;
		build.cachedNames = [for (ir in uniqueIr) ir.name];
		build.retyped = uniqueSorted(retyped);
		build.regenerated = build.cachedNames.copy();
		dropUnusedKeyPathFields(typedNew, build.cached);
		// Nothing reads typing reads, signatures, or per-unit records past lowering on a one-shot build.
		build.reads = null;
		build.inferredSignatures = [];
		build.keyPathUses = [];
		build.typedUnits = [];
		build.anonymousUnits = [];
		var doneSample = AllocationMeter.sample();
		build.allocationAfterFunctions = doneSample;
		build.allocationAfterIndexPublication = doneSample;
		build.allocationBeforeModulePrune = doneSample;
		build.allocationAfterModulePrune = doneSample;
		build.allocationAfterPrune = doneSample;
		build.irGenerationDoneAt = now();
	}

	/**
	 * Each typed function into its module's state, with the dependencies and queries typing recorded for it, and lowered to IR
	 * when the build lowers.
	 */
	static function publishFunctions(build:FrontendBuild):Void {
		var context = build.context,
			token = build.token,
			rollbackModules = build.rollbackModules,
			typedNew = build.typed(),
			generator = build.generator,
			owners = build.semanticAssembly.owners,
			generatedByModule = build.semanticAssembly.generatedByModule,
			invalidated = build.semanticAssembly.invalidated,
			keyPathUses = build.keyPathUses,
			retyped = build.retyped,
			regenerated = build.regenerated,
			indexSemantics = build.indexSemantics,
			lowerToIr = build.lowerToIr,
			generation = context.state.irGeneration,
			releasesBodies = context.options.keepSession && !indexSemantics,
			indexedBodies = context.indexedBodyModules;
		var touchedModules:Map<String, Bool> = [],
			typedByName:Map<String, compiler.types.TypedAst.TypedFunction> = [],
			generatedFunctions:Map<String, Bool> = [],
			closureObjects = build.closureObjects;
		build.closureObjects = null;
		build.touchedModules = touchedModules;
		build.typedByName = typedByName;
		for (fn in typedNew.functions) {
			typedByName.set(fn.name, fn);
			if (!owners.exists(fn.name))
				generatedFunctions.set(fn.name, true);
		}
		// Reversed with the typing order (`--reverse-typing-order`): what a function lowers to must not depend on the functions
		// lowered before it (ADR 0036).
		var publishOrder = typedNew.functions;
		if (context.options.reverseTypingOrder) {
			publishOrder = publishOrder.copy();
			publishOrder.reverse();
		}
		var preGenerated:Null<Array<Null<IrFunction>>> = null,
			threads = compiler.ir.pipeline.IrFunctionStages.irThreads();
		if (lowerToIr && threads > 1 && publishOrder.length >= 64) {
			var pending:Array<Int> = [];
			for (pos in 0...publishOrder.length) {
				var fn = publishOrder[pos];
				if (fn.releasedReaches != null)
					continue;
				var module = resolveFunctionModule(fn, owners, typedByName, null, typedNew.classes),
					current:ModuleState = context.state.modules.get(module),
					unit = current == null ? null : current.units.get(fn.name);
				if (unit != null && unit.typed == fn && !unit.irPending && unit.ir != null)
					continue;
				pending.push(pos);
			}
			if (pending.length >= 64) {
				var generatedIr:Array<Null<IrFunction>> = [];
				generatedIr.resize(publishOrder.length);
				compiler.core.Parallel.forEachWith(pending.length, threads, () -> generator.workerClone(),
					(index, worker) -> {
						checkCancelled(token);
						var pos = pending[index];
						generatedIr[pos] = worker.generateFunction(publishOrder[pos]);
					});
				preGenerated = generatedIr;
			}
		}
		for (pos in 0...publishOrder.length) {
			var fn = publishOrder[pos];
			checkCancelled(token);
			checkLambdaOrigin(fn);
			var generated = generatedFunctions.exists(fn.name),
				module = resolveFunctionModule(fn, owners, typedByName, null, typedNew.classes);
			if (generated) {
				var generatedNames:Map<String, Bool>;
				if (generatedByModule.exists(module))
					generatedNames = generatedByModule.get(module);
				else {
					generatedNames = [];
					generatedByModule.set(module, generatedNames);
				}
				generatedNames.set(fn.name, true);
			}
			var current:ModuleState = context.state.modules.get(module),
				keyPathRecord = keyPathUses.get(fn.name),
				semanticOrigin = fn.origin,
				semanticallyInvalidated = invalidated.exists(fn.name) || semanticOrigin != null
					&& invalidated.exists(semanticOrigin);
			if (semanticallyInvalidated)
				retyped.push(fn.name);
			// A function kept as the last build made it, already published at this module's current revision with its IR
			// and key paths unchanged, needs no copy of the module state.
			var unit = current == null ? null : current.units.get(fn.name);
			if (unit != null && unit.typed == fn && unit.typedAt == current.revision
				&& unit.keyPathUses == keyPathRecord
				&& !(indexSemantics && current.semanticModel != null && !defaultCopy(build, fn))
				&& lowerToIr && !unit.irPending && unit.ir != null)
				continue;
			touchedModules.set(module, true);
			var state = context.state.writableState(module, rollbackModules),
				held = state.units.typed(fn.name);
			state.units.setTyped(fn.name, fn, state.revision, keyPathRecord);
			// A function kept as the last build made it keeps the objects it made then.
			if (held != fn) {
				ModuleFunctionEdges.changed(state, fn.name);
				keepMadeObjects(state, fn.name, objectsMadeBy(fn, closureObjects));
			}
			var model = state.semanticModel;
			if (indexSemantics && model != null && !defaultCopy(build, fn)) {
				if (indexedBodies == null || indexedBodies.exists(module)) {
					model.index.indexTypedFunction(fn, context.state.semanticWorkspace.resolveSymbolId,
						context.state.semanticWorkspace.resolveEnumCaseId, token);
					state.unindexedBodies.remove(fn.name);
				} else {
					model.index.indexTypedSignature(fn, context.state.semanticWorkspace.resolveSymbolId);
					state.unindexedBodies.set(fn.name, true);
				}
			}
			if (lowerToIr) {
				var previous = state.units.irPending(fn.name) ? null : state.units.ir(fn.name);
				// Typed to the very function the module holds (a helper kept as the last build made it): its IR is the one it has.
				if (held == fn && previous != null)
					continue;
				var pre = preGenerated == null ? null : preGenerated[pos],
					ir = pre != null ? pre : fn.releasedReaches == null
						? generator.generateFunction(fn) : releasedIr(generation, fn),
					key = ir.symbol.id,
					kept = generation.kept(key);
				if (releasesBodies && fn.releasedReaches == null)
					build.releasedBodies.push(fn);
				// A helper is owned by the module of the code that asked for it first, which another build can ask from elsewhere:
				// the IR it had is the database's, under its name.
				if (previous == null && generated)
					previous = kept;
				state.units.setIrPending(fn.name, false);
				// What the session keeps of the IR it had is its body alone: the new IR is compared as rows, encoded, and keeps that
				// encoding as its body, which the encode point then takes as it is.
				if (kept != null)
					ir.encodedBody();
				// Typed again to the IR it already had (a helper every build types from the program's requests, an edit that changes
				// nothing the function compiles to): the function keeps that IR, so nothing after it sees a change.
				var made = generation.put(context.state.queries, key, ir);
				if (state.units.ir(fn.name) != made)
					ModuleFunctionEdges.changed(state, fn.name);
				state.units.setIr(fn.name, made);
				keepIrFacts(context, made);
				if (made != previous)
					regenerated.push(fn.name);
			} else
				state.units.setIrPending(fn.name, true);
		}
		if (context.options.checkReuse)
			checkClosureObjectsOwned(typedNew.functions, closureObjects);
		publishUnitReads(build);
		publishStructures(build);
		publishDeclarationTypeDigests(build);
		publishInferredSignatures(build);
		publishTypedBodies(build);
		build.allocationAfterFunctions = AllocationMeter.sample();
	}

	/** The objects among `made` (this build's closure objects) that typing `fn` made: the environment it runs in, its locals' cells. */
	static function objectsMadeBy(fn:compiler.types.TypedAst.TypedFunction,
			made:Map<String, IrObject>):Null<Array<IrObject>> {
		var environment = fn.owner == null ? null : made.get(fn.owner),
			result = environment == null ? null : [environment];
		for (cell in fn.cells) {
			var object = made.get(cell);
			if (object != null) {
				if (result == null)
					result = [];
				result.push(object);
			}
		}
		return result;
	}

	/**
	 * Gives function `name` of `state`, which a build copied for writing, the objects it made, or none when null. An object made
	 * again the same is the one the function had, so what compares objects downstream finds the same object.
	 */
	static function keepMadeObjects(state:ModuleState, name:String, objects:Null<Array<IrObject>>):Void {
		var unit = state.units.get(name), previous = unit == null ? null : unit.made;
		if (objects != null && previous != null)
			for (index in 0...objects.length)
				for (object in previous)
					if (compiler.ir.model.IrDeclarationEquality.sameObject(object, objects[index]))
						objects[index] = object;
		state.units.setMade(name, objects);
	}

	/** Check mode: every object this build's typing made for closures has a function that made it, which keeps it. */
	/**
	 * Makes the facts retention reads of a unit's IR while the IR is at hand, in a compile that keeps its session: the next build
	 * retains from them rather than reading every body again, and the query store writes them with the unit.
	 */
	static inline function keepIrFacts(context:CompilationContext, ir:IrFunction):Void
		if (context.options.keepSession)
			ModuleFunctionEdges.UnitIrFacts.within(context.state.unitIrFacts, ir);

	static function checkClosureObjectsOwned(functions:Array<compiler.types.TypedAst.TypedFunction>,
			made:Map<String, IrObject>):Void {
		var owned:Map<String, Bool> = [];
		for (fn in functions) {
			var objects = objectsMadeBy(fn, made);
			if (objects != null)
				for (object in objects)
					owned.set(object.name, true);
		}
		for (name in made.keys())
			if (!owned.exists(name))
				throw new InternalError('the closure object "$name" has no function that made it');
	}

	/**
	 * Records what each unit typed in this build read, as of this build's revision, with the module whose state holds it: the next
	 * build types it again only when one of those facts changed after that. The records are written in the build's transaction,
	 * which taking the build commits (`DeclarationFacts.recordUnit`).
	 */
	static function publishUnitReads(build:FrontendBuild):Void {
		var reads = build.reads;
		if (reads == null)
			return;
		var context = build.context,
			facts = context.state.declarationFacts,
			owners = build.semanticAssembly.owners;
		// A generic owner's specialization is held where its methods are.
		var specializationMethods = [
			for (classDecl in build.typed().classes)
				if (classDecl.specializationOrigin != null && classDecl.methods.length > 0)
				classDecl.name => classDecl.methods[0].name
		];
		for (unit => read in reads.units) {
			var method = specializationMethods.get(unit),
				module = unitModule(method ?? unit, owners, build.typedByName)
					?? build.semanticAssembly.defaultUnits.get(unit);
			// A unit no function holds (a generic body typed for its errors alone) is read by nothing; an interface's default is
			// its module's.
			if (module == null)
				continue;
			// A unit typed for its errors alone uses nothing of the program's: what it used is kept only while code asks for it.
			var specializations:Null<Array<Int>> = null;
			if (!reads.checkOnly.exists(unit))
				for (fact in read)
					if (facts.aspect(fact) == compiler.semantic.DeclarationFacts.FactAspect.Unit
						&& compiler.semantic.GeneratedNames.isSpecialization(facts.name(fact))) {
						if (specializations == null)
							specializations = [];
						specializations.push(fact);
					}
			var id = facts.id(compiler.semantic.DeclarationFacts.FactAspect.Unit, unit), before = facts.unitRecord(id);
			// A function's edges read its unit's record (`ModuleFunctionEdges.helperEdge`): the module a record moves away from (a
			// helper another module asked for first this time) holds edges made from it, which no longer hold.
			if (before != null && before.module != module && context.state.modules.exists(before.module))
				ModuleFunctionEdges.changed(context.state.writableState(before.module, build.rollbackModules), unit);
			facts.recordUnit(id,
				new compiler.semantic.DeclarationFacts.UnitReads(facts.revision, read, module, specializations,
				reads.standalone.exists(unit)));
		}
	}

	/**
	 * Keeps with each unit's module the structures it met in this build (`ModuleStructures`): a unit typed again gives its own, and
	 * one this build only registered (a kept function's signature) adds to what it had. A module is written only when what it keeps
	 * changes.
	 */
	static function publishStructures(build:FrontendBuild):Void {
		var context = build.context, met = build.anonymousUnits;
		// Nothing reads them past this: the modules keep what a later build lists.
		build.anonymousUnits = [];
		if (!context.options.keepSession)
			return;
		var owners = build.semanticAssembly.owners, typed = build.typedUnits;
		function publish(unit:String, types:Null<Array<compiler.types.TypedAst.TypedAnonymous>>):Void {
			// A generic owner's specialization keeps the structures of its members, and of what was made for them (their lambdas,
			// their helpers), itself (`SessionState.ownerSpecializations`), and goes with them when no code asks for it any more.
			var made = unit, fn = build.typedByName.get(unit);
			while (true) {
				if (compiler.semantic.GeneratedNames.inOwnerSpecialization(made))
					return;
				var origin = fn == null ? null : fn.origin;
				if (origin == null)
					break;
				made = origin;
				fn = build.typedByName.get(origin);
			}
			var module = unitModule(unit, owners, build.typedByName),
				state = module == null ? null : context.state.modules.get(module);
			if (module == null || state == null)
				return;
			var kept = state.structures == null ? null : state.structures.get(unit);
			if (!typed.exists(unit) && kept != null && types != null)
				types = unionByName(kept, types);
			if (sameStructures(kept, types))
				return;
			ModuleStructures.set(context.state.writableState(module, build.rollbackModules), unit, types);
		}
		for (unit => types in met)
			publish(unit, types);
		for (unit in typed.keys())
			if (!met.exists(unit))
				publish(unit, null);
	}

	/** The structures of `left` and `right`, each ordered by name, as one list ordered by name. */
	static function unionByName(left:Array<compiler.types.TypedAst.TypedAnonymous>,
			right:Array<compiler.types.TypedAst.TypedAnonymous>):Array<compiler.types.TypedAst.TypedAnonymous> {
		var result:Array<compiler.types.TypedAst.TypedAnonymous> = [], at = 0, from = 0;
		while (at < left.length || from < right.length) {
			var compared = at >= left.length ? 1 : from >= right.length ? -1 : Reflect.compare(left[at].name,
				right[from].name);
			if (compared <= 0) {
				result.push(left[at++]);
				if (compared == 0)
					from++;
			} else
				result.push(right[from++]);
		}
		return result.length == left.length ? left : result;
	}

	static function sameStructures(left:Null<Array<compiler.types.TypedAst.TypedAnonymous>>,
			right:Null<Array<compiler.types.TypedAst.TypedAnonymous>>):Bool {
		if (left == right)
			return true;
		if (left == null || right == null || left.length != right.length)
			return false;
		for (index in 0...left.length)
			if (left[index].name != right[index].name)
				return false;
		return true;
	}

	/**
	 * The module whose state holds unit `unit`: its function's, the class's for a field initializer or an inline constant, and the
	 * module of the code that first asked for a specialization.
	 */
	static function unitModule(unit:String, owners:Map<String, String>,
			typedByName:Map<String, compiler.types.TypedAst.TypedFunction>):Null<String> {
		var owner = owners.get(unit);
		if (owner != null)
			return owner;
		var typed = typedByName.get(unit);
		if (typed != null)
			return resolveFunctionModule(typed, owners, typedByName, null);
		if (StringTools.startsWith(unit, compiler.types.typing.TypingSession.INLINE_CONSTANT_PREFIX)) {
			var field = unit.substr(compiler.types.typing.TypingSession.INLINE_CONSTANT_PREFIX.length);
			return owners.get(compiler.core.QualifiedName.parentOrEmpty(field) + ".new");
		}
		return initializerModule(unit, owners);
	}

	/**
	 * Each unannotated declaration typed in this build publishes the type it was typed with (`ModuleState.declarationTypeDigests`).
	 * With `--check-reuse`, a declaration whose type differs from the one published before must have had every reader recorded
	 * against it typed again: a reader that kept its body was typed against the old type, which a fresh build would not do.
	 */
	static function publishDeclarationTypeDigests(build:FrontendBuild):Void {
		var context = build.context,
			owners = build.semanticAssembly.owners,
			inferred = build.semanticAssembly.inferredDeclarations,
			changed:Array<{declaration:String, before:String, after:String}> = [];
		function publish(module:Null<String>, declaration:String, type:CompilerType):Void {
			if (module == null)
				return;
			var state = context.state.modules.get(module);
			if (state == null)
				return;
			var digest = SemanticSignature.type(type),
				before = state.declarationTypeDigests.get(declaration);
			if (before == digest)
				return;
			if (before != null)
				changed.push({declaration: declaration, before: before, after: digest});
			context.state.writableState(module, build.rollbackModules).declarationTypeDigests.set(declaration, digest);
		}
		for (fn in build.typed().functions)
			if (inferred.exists(fn.name))
				publish(owners.get(fn.name), fn.name,
					TFunction([for (argument in fn.arguments) argument.type], fn.result, []));
		var previous = context.state.typedDeclarations,
			previousClasses = previous == null ? null : previous.classes,
			classes = build.typed().classes;
		for (index in 0...classes.length) {
			var classDecl = classes[index];
			// An unchanged TypedClass kept by identity from the last committed build already has its field digests published.
			if (previousClasses != null && index < previousClasses.length && previousClasses[index] == classDecl)
				continue;
			for (field in classDecl.fields) {
				var key = classDecl.name + "." + field.name;
				if (inferred.exists(key))
					publish(owners.get(classDecl.name + ".new"), key, field.type);
			}
		}
		if (!context.options.checkReuse || changed.length == 0)
			return;
		var facts = context.state.declarationFacts, reads = build.reads;
		for (change in changed) {
			// The unit that gives the declaration its type, which its readers read (`TypingSession.readUnit`).
			var unit = inferredUnit(change.declaration, owners, build.typed());
			var fact = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, unit);
			if (fact < 0)
				continue;
			for (id in 0...facts.resultLimit) {
				var record = facts.unitRecord(id);
				if (record == null || build.names.indexOf(record.module) < 0 || record.reads.indexOf(fact) < 0)
					continue;
				var reader = facts.name(id);
				if (reads == null || !reads.units.exists(reader))
					throw new InternalError('--check-reuse: "${change.declaration}" changed type from ${change.before} to ${change.after}, '
						+ 'but "$reader", which read it, kept the body typed against the old one');
			}
		}
	}

	/** The unit that types unannotated declaration `declaration`: its function, or its field's initializer or inline constant. */
	static function inferredUnit(declaration:String, owners:Map<String, String>, typed:TypedProgram):String {
		if (owners.exists(declaration)
			&& !owners.exists(compiler.core.QualifiedName.parentOrEmpty(declaration) + ".new"))
			return declaration;
		var owner = compiler.core.QualifiedName.parentOrEmpty(declaration),
			name = compiler.core.QualifiedName.last(declaration);
		for (classDecl in typed.classes)
			if (classDecl.name == owner)
				for (field in classDecl.fields)
					if (field.name == name)
						return field.isInline ? compiler.types.typing.TypingSession.INLINE_CONSTANT_PREFIX + declaration
							: compiler.semantic.InitializerUnit.of(owner,
							name);
		return declaration;
	}

	/**
	 * What the typer takes of the build's declarations from the session: the declaration keys of each module, put in the session's
	 * database, the kept ones for a module that keeps its canonical declarations (`SessionState.declarationKeys`); and the signatures
	 * of the unannotated functions earlier builds typed (`ModuleState.inferredSignatures`), read from the module that owns each, which
	 * the typer gives the functions it does not type again.
	 */
	/** What `@:only` left out of the modules `names` for the build's target, by type and by `Type.member`. */
	static function leftOutDeclarations(context:CompilationContext,
			names:Array<String>):Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration> {
		var result:Map<String, compiler.semantic.TargetOnly.LeftOutDeclaration> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null)
				for (declaration in state.leftOut)
					result.set(declaration.member == null
						? declaration.type : declaration.type + "." + declaration.member,
						declaration);
		}
		return result;
	}

	static function keptDeclarations(context:CompilationContext, names:Array<String>, owners:Map<String, String>,
			typeUses:Map<String, compiler.types.typing.ProgramTypeUses>):compiler.types.typing.ProgramTyper
		.KeptDeclarations {
		var state = context.state, kind = state.declarationKeys, moduleKeys = [];
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null)
				continue;
			var id = state.inputs.moduleId(name), kept = kind.kept(id);
			if (kept == null
				|| !kept.madeFrom(module.canonicalClasses, module.canonicalAbstracts, module.canonicalEnums,
				module.canonicalInterfaces, module.canonicalProgramFunctions))
				kept = new compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys(module.canonicalClasses,
					module.canonicalAbstracts, module.canonicalEnums, module.canonicalInterfaces,
					module.canonicalProgramFunctions);
			moduleKeys.push(kind.put(state.queries, id, kept));
		}
		var modules = state.modules;
		function signature(key:String):Null<compiler.types.DeclarationTypes.InferredSignature> {
			var owner = owners.get(key), module = owner == null ? null : modules.get(owner);
			return module == null ? null : module.inferredSignatures.get(key);
		}
		var previous = state.programTypeUses, keepsSession = context.options.keepSession;
		return {moduleKeys: moduleKeys,
			signature: signature,
			check: context.options.checkReuse,
			typeUses: keepsSession ? name -> previous.get(name) : null,
			keepTypeUses: keepsSession ? (name, uses) -> typeUses.set(name, uses) : null,
			keptFunction: name -> {
				var owner = owners.get(name), module = owner == null ? null : modules.get(owner);
				module == null ? null : module.units.typed(name);
			},
				declares: name -> owners.exists(name)};
	}

	/** Whether `fn` is a class's copy of an interface default, or made from one (a lambda in it). */
	static function defaultCopy(build:FrontendBuild, fn:compiler.types.TypedAst.TypedFunction):Bool {
		var copies = build.semanticAssembly.defaultCopies, origin = fn.origin;
		return copies.exists(fn.name) || origin != null && copies.exists(origin);
	}

	/**
	 * Keeps the signature of each unannotated function this build typed in its module, for the next build to seed. A function this
	 * build selected but did not type (a generic one nothing read) loses its entry, which its edit may have made wrong.
	 */
	static function publishInferredSignatures(build:FrontendBuild):Void {
		var context = build.context,
			owners = build.semanticAssembly.owners,
			selected = build.semanticAssembly.selected;
		if (!Maps.isEmpty(selected))
			for (name in build.names) {
				var state = context.state.modules.get(name);
				if (state == null || Maps.isEmpty(state.inferredSignatures))
					continue;
				var stale:Null<Array<String>> = null;
				for (key in state.inferredSignatures.keys())
					if (selected.exists(key) && !build.inferredSignatures.exists(key)) {
						if (stale == null)
							stale = [];
						stale.push(key);
					}
				if (stale != null) {
					var writable = context.state.writableState(name, build.rollbackModules);
					for (key in stale)
						writable.inferredSignatures.remove(key);
				}
			}
		for (key => signature in build.inferredSignatures) {
			var module = owners.get(key);
			if (module != null && context.state.modules.exists(module))
				context.state.writableState(module, build.rollbackModules).inferredSignatures.set(key, signature);
		}
	}

	/**
	 * Records in each module the bodies this build typed, kept or pruned, and forgets those that changed and that it did not
	 * type: the next build selects and walks by them (`ModuleUnit.typedBody`).
	 */
	static function publishTypedBodies(build:FrontendBuild):Void {
		var context = build.context, owners = build.semanticAssembly.owners, selected = build.semanticAssembly.selected;
		function record(name:String, typed:Bool):Void {
			var module = owners.get(name), state = module == null ? null : context.state.modules.get(module);
			if (state == null || state.units.typedBody(name) == typed)
				return;
			var writable = context.state.writableState(module, build.rollbackModules);
			writable.units.setTypedBody(name, typed);
		}
		for (name in selected.keys())
			record(name, true);
		for (name in build.semanticAssembly.invalidated.keys())
			if (!selected.exists(name))
				record(name, false);
	}

	/** Indexes the bodies this build checked alone (`FrontendBuild.checkedBodies`) in their modules. */
	static function indexCheckedBodies(build:FrontendBuild,
			bodies:Array<compiler.types.typing.TypingMetrics.CheckedBody>):Void {
		var context = build.context,
			assembly = build.semanticAssembly,
			indexedBodies = context.indexedBodyModules;
		for (body in bodies) {
			var module = assembly.owners.get(body.unit) ?? assembly.defaultUnits.get(body.unit);
			if (module == null || !build.reindexedModules.exists(module))
				continue;
			var state = context.state.modules.get(module), model = state == null ? null : state.semanticModel;
			if (model != null) {
				if (indexedBodies == null || indexedBodies.exists(module))
					model.index.indexTypedFunction(body.typed, context.state.semanticWorkspace.resolveSymbolId,
						context.state.semanticWorkspace.resolveEnumCaseId, build.token, body.ownerKind);
				else
					model.index.indexTypedSignature(body.typed, context.state.semanticWorkspace.resolveSymbolId);
			}
		}
	}

	static function publishIndex(build:FrontendBuild):Void {
		if (build.indexSemantics) {
			indexTypedInitializers(build.context, build.typed(), build.reindexedModules);
			indexCheckedBodies(build, build.checkedBodies);
			// An unannotated function's signature, as the table gave it, also where this build did not index its body.
			for (module in build.reindexedModules.keys()) {
				var state = build.context.state.modules.get(module);
				if (state != null)
					for (key => signature in state.inferredSignatures)
						recordInferredSignature(build.context, module, key, signature);
			}
		}
		build.allocationAfterIndexPublication = AllocationMeter.sample();
	}

	/**
	 * After an edit that can have stopped the program reaching a library body (`SemanticAssemblyResult.wholeReach`), drops each
	 * library body it no longer reaches, which a fresh build would not type (docs/design/DEMAND_TYPING.md, "Incremental builds").
	 * A body stays while the walk reaches it, or while typed code of a function that stays reaches it, by the rule typing's closure
	 * follows (`ReachedBodies.reachesOf`): the mark starts from what the walk reached and follows typed code, and a function
	 * marked keeps its origin and the lambdas and helpers made for it. A function made for a body dropped goes with it. A body
	 * dropped is forgotten as typed too (`ModuleUnit.typedBody`), so the program reaching it again types it again.
	 */
	static function sweepUnreachedBodies(build:FrontendBuild):Void {
		var whole = build.semanticAssembly.wholeReach, checked = build.semanticAssembly.checkedReach;
		if (whole != null) {
			for (module => list in unreachedBodies(build, whole)) {
				var state = build.context.state.writableState(module, build.rollbackModules);
				removeCachedFunctions(build.context.state, state, list);
				for (name in list)
					state.units.setTypedBody(name, false);
				build.touchedModules.set(module, true);
			}
		} else if (checked != null) {
			// The edit was taken to leave every body reached: `--check-reuse` holds the build to it.
			var unreached = [for (list in unreachedBodies(build, checked)) for (name in list) name];
			if (unreached.length > 0) {
				unreached.sort(Reflect.compare);
				throw new InternalError('--check-reuse: the build kept bodies the program no longer reaches, though nothing in the edit was taken to drop one: ${unreached.join(", ")}');
			}
		}
	}

	/** The library bodies `whole` (what the walk reaches) and typed code no longer reach, and the functions made for them, by module. */
	static function unreachedBodies(build:FrontendBuild, whole:Map<String, Bool>):Map<String, Array<String>> {
		var context = build.context, modules = context.state.modules, owners = build.semanticAssembly.owners;
		var hasLibraryBodies = false;
		for (module in build.names) {
			var state = modules.get(module);
			if (state != null && state.packageCode)
				for (unit in state.units.all)
					if (unit.typed != null) {
						hasLibraryBodies = true;
						break;
					}
			if (hasLibraryBodies)
				break;
		}
		if (!hasLibraryBodies)
			return [];
		var holders:Map<String, ModuleState> = [], madeFor:Map<String, Array<String>> = [];
		for (module in build.names) {
			var state = modules.get(module);
			if (state != null) {
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn == null)
						continue;
					holders.set(name, state);
					var origin = fn.origin;
					// What was made for a function lives with it, as the prune keeps it: its parts (lambdas, its dispatch entry)
					// and the helpers it first asked for. A specialization lives only while something asks for it.
					if (origin != null && fn.originKind != compiler.types.TypedAst.FunctionOriginKind.Specialization) {
						var made = madeFor.get(origin);
						if (made == null) {
							made = [];
							madeFor.set(origin, made);
						}
						made.push(name);
					}
				}
			}
		}
		var classes:Map<String, compiler.syntax.Ast.AstClass> = [
			for (declaration in build.semanticAssembly.canonicalProgram.classes) declaration.name => declaration
		];
		// The mark is over units: a function, a field's initializer, a struct's constructor, a specialized owner. A live unit
		// makes live what its record says typing it asked for (the specializations and helpers it used), what its typed code
		// reaches, the shared helpers it uses (as the prune keeps them, `ProgramUnits`), and what was
		// made for it.
		var facts = context.state.declarationFacts;
		var marked:Map<String, Bool> = [], queue:Array<String> = [];
		function live(name:String):Void
			if (!marked.exists(name)) {
				marked.set(name, true);
				queue.push(name);
			}
		// Field initializers are typed with their class, not as functions: a static one runs at start-up, as a fresh build's walk
		// has every static initializer a root, and an instance one runs in the constructor of the class it is created with.
		var typedClasses:Map<String, compiler.types.TypedAst.TypedClass> = [
			for (declaration in build.typed().classes) declaration.name => declaration
		];
		var created:Map<String, Bool> = [];
		function create(name:String):Void {
			var current:Null<String> = name;
			while (current != null && !created.exists(current)) {
				created.set(current, true);
				var typedClass = typedClasses.get(current);
				if (typedClass != null)
					for (field in typedClass.fields) {
						var initializer = field.initializer;
						if (!field.isStatic && initializer != null) {
							live(compiler.semantic.InitializerUnit.of(current, field.name));
							compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfInitializer(initializer, live,
								create);
						}
					}
				var declaration = classes.get(current);
				if (declaration == null)
					return;
				// An implicit constructor is derived (`SemanticAssemblyResult.derived`), not among the declared methods.
				live(current + ".new");
				for (method in declaration.methods)
					live(current + "." + method.name);
				current = switch declaration.base {
					case NamedType(base), AppliedType(base, _): base;
					default: null;
				};
			}
		}
		// A member of a specialized owner the program has is kept with it, as the prune keeps it (`keepsPrune`).
		var currentSpecializedOwners = build.currentSpecializedOwners;
		for (name => holder in holders) {
			var fn = holder.units.typed(name);
			if (fn == null)
				continue;
			var physicalOwner = fn.physicalOwner;
			if (whole.exists(name) || !holder.packageCode && fn.origin == null
				|| physicalOwner != null && currentSpecializedOwners.exists(physicalOwner))
				live(name);
		}
		var reads = build.reads;
		if (reads != null)
			for (name in reads.programUnits.keys())
				live(name);
		for (typedClass in typedClasses)
			for (field in typedClass.fields) {
				var initializer = field.initializer;
				if (field.isStatic && initializer != null) {
					live(compiler.semantic.InitializerUnit.of(typedClass.name, field.name));
					compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfInitializer(initializer, live, create);
				}
			}
		while (queue.length > 0) {
			var name = queue.pop() ?? "";
			var record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, name));
			if (record != null)
				for (fact in record.reads)
					if (facts.aspect(fact) == compiler.semantic.DeclarationFacts.FactAspect.Unit)
						live(facts.name(fact));
			var made = madeFor.get(name);
			if (made != null)
				for (child in made)
					live(child);
			var holder = holders.get(name);
			if (holder == null)
				continue;
			var fn = holder.units.typed(name);
			if (fn == null)
				continue;
			var edge = ModuleFunctionEdges.helperEdges(holder, facts, context.state.unitIrFacts).get(name),
				helpers = edge == null ? null : edge.uses;
			if (helpers != null)
				for (helper in helpers)
					live(helper);
			var physicalOwner = fn.physicalOwner;
			if (physicalOwner != null)
				live(physicalOwner);
			var released = fn.releasedReaches;
			if (released != null)
				released.follow(live, create);
			else
				compiler.types.typing.ProgramTyper.ReachedBodies.reachesOfFunction(fn, live, create);
		}
		// What the sweep can drop: a library body nothing reaches, and a function made for one that nothing live asks for. A body the program no longer declares is not one: the prune drops it as it is no
		// module's.
		var declared:Null<Map<String, Bool>> = null;
		function dropped(name:String):Bool {
			if (marked.exists(name))
				return false;
			var current:Null<String> = name, seen = 0;
			while (current != null && seen++ < 64) {
				var holder = holders.get(current);
				if (holder == null)
					return false;
				var fn = holder.units.typed(current);
				if (fn == null)
					return false;
				var origin = fn.origin;
				if (origin == null) {
					if (!holder.packageCode || owners.get(current) != holder.name)
						return false;
					if (declared == null)
						declared = [for (decl in build.semanticAssembly.functions) decl.name => true];
					return declared.exists(current);
				}
				current = origin;
			}
			return false;
		}
		var byModule:Map<String, Array<String>> = [];
		for (name => holder in holders)
			if (dropped(name)) {
				var module = holder.name, list = byModule.get(module);
				if (list == null) {
					list = [];
					byModule.set(module, list);
				}
				list.push(name);
			}
		for (list in byModule)
			list.sort(Reflect.compare);
		return byModule;
	}

	/**
	 * Bumps the type version of the modules typing touched, and drops each module's cached functions that no longer belong to it. A
	 * module whose prune can find only what its last one found takes that one as it is (`keepsPrune`), so a build prunes the modules
	 * its edit reached; `--check-reuse` prunes every module afresh beside it and compares (`checkPrune`).
	 */
	static function pruneCachedFunctions(build:FrontendBuild):Void {
		if (build.semanticAssembly.settledFromStore == true) {
			build.allocationBeforeModulePrune = AllocationMeter.sample();
			build.allocationAfterModulePrune = build.allocationBeforeModulePrune;
			build.retyped = [];
			build.allocationAfterPrune = build.allocationBeforeModulePrune;
			return;
		}
		var context = build.context,
			modules = context.state.modules,
			names = build.names,
			owners = build.semanticAssembly.owners;
		sweepUnreachedBodies(build);
		for (module in build.touchedModules.keys())
			if (modules.exists(module))
				modules.get(module).typeVersion++;
		build.allocationBeforeModulePrune = AllocationMeter.sample();
		// Which shared helpers and specializations stay: those of the program's units.
		var reached = programUnits(build), called:Map<String, Bool> = [];
		for (module in names) {
			var state = modules.get(module);
			if (state != null)
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn == null)
						continue;
					if (ModuleFunctionEdges.shared(fn) && reached.has(name))
						called.set(name, true);
				}
		}
		var count = ++context.state.prunes;
		var fresh = context.options.checkReuse ? freshPrune(build, called, reached) : null;
		var changed = modulesChangedForPrune(build),
			derived:Null<Map<String, Array<String>>> = null;
		for (name in names) {
			checkCancelled(build.token);
			var state = modules.get(name), settled = !changed.exists(name);
			if (state == null || settled && keepsPrune(build, state, count, called, reached))
				continue;
			if (derived == null)
				derived = derivedByModule(build);
			var verdict = pruneModule(build, name, state, owners, ownedFunctions(build, state, derived), called,
				reached);
			applyPrune(build, name, state, verdict, reached, settled ? count : -1);
		}
		if (fresh != null)
			checkPrune(build, fresh);
		pruneUnusedKeyPathHelpers(context, names, build.rollbackModules);
		build.allocationAfterModulePrune = AllocationMeter.sample();
		build.retyped = uniqueSorted(build.retyped);
		build.allocationAfterPrune = AllocationMeter.sample();
	}

	/** The program's units, which the prune keeps (`ProgramUnits`). */
	static function programUnits(build:FrontendBuild):ProgramUnits.ProgramUnitsMark {
		var reads = build.reads;
		return ProgramUnits.of({
			session: build.context.state,
			names: build.names,
			owners: build.semanticAssembly.owners,
			invalidated: build.semanticAssembly.invalidated,
			typedByName: build.typedByName,
			currentSpecializedOwners: build.currentSpecializedOwners,
			setUp: reads == null ? null : reads.programUnits,
			reachMayDrop: build.semanticAssembly.wholeReach != null,
			checkReuse: build.context.options.checkReuse
		});
	}

	/**
	 * The modules whose prune may find what their last one did not, besides what `keepsPrune` checks: those typing wrote to, those
	 * holding a declaration the build invalidated, and those holding a unit whose record the build wrote or removed (a function made
	 * from another declaration, such as an interface variable's accessor, goes with that declaration, in a module no edit touched).
	 */
	static function modulesChangedForPrune(build:FrontendBuild):Map<String, Bool> {
		var owners = build.semanticAssembly.owners,
			facts = build.context.state.declarationFacts,
			changed:Map<String, Bool> = [for (module in build.touchedModules.keys()) module => true];
		for (name in build.semanticAssembly.invalidated.keys()) {
			var module = owners.get(name) ?? initializerModule(name, owners);
			if (module == null) {
				var record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, name));
				if (record != null)
					module = record.module;
			}
			if (module != null)
				changed.set(module, true);
		}
		facts.modulesWrittenInBuild(changed);
		return changed;
	}

	/**
	 * Takes the module's last prune as it is (`ModuleFunctionEdges.keptPrune`) when what it read of this build is as it was: none of
	 * the generated functions it kept (those with an origin, `applyPrune` holds it to that), nor their origins, was typed again or
	 * invalidated, each specialization and shared helper among them is still one of the program's units (`ProgramUnits`; a shared
	 * helper kept only for its origin makes the module prune in full), and the specialized owners they are members of are still the program's. The kept
	 * functions get the module as their owner again, as the prune gave them, which every build's owners need.
	 */
	static function keepsPrune(build:FrontendBuild, state:ModuleState, count:Int, called:Map<String, Bool>,
			reached:ProgramUnits.ProgramUnitsMark):Bool {
		var kept = ModuleFunctionEdges.keptPrune(state, count);
		if (kept == null || state.units.anyPending())
			return false;
		var typedByName = build.typedByName,
			invalidated = build.semanticAssembly.invalidated,
			currentSpecializedOwners = build.currentSpecializedOwners;
		for (name in kept) {
			var fn = state.units.typed(name);
			if (fn == null)
				return false;
			var origin = fn.origin;
			if (typedByName.exists(name) || invalidated.exists(name) || origin == null || typedByName.exists(origin)
				|| invalidated.exists(origin))
				return false;
			var physicalOwner = fn.physicalOwner;
			if (physicalOwner != null) {
				if (!currentSpecializedOwners.exists(physicalOwner))
					return false;
			} else if (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization
				&& !reached.has(name))
				return false;
			if (!called.exists(name) && ModuleFunctionEdges.shared(fn))
				return false;
		}
		var owners = build.semanticAssembly.owners;
		for (name in kept)
			owners.set(name, state.name);
		ModuleFunctionEdges.keepPrune(state, count, null, true);
		return true;
	}

	/** The functions the build made from other declarations (`SemanticAssemblyResult.derived`), by the module that owns each. */
	static function derivedByModule(build:FrontendBuild):Map<String, Array<String>> {
		var owners = build.semanticAssembly.owners,
			result:Map<String, Array<String>> = [];
		for (name in build.semanticAssembly.derived) {
			var owner = owners.get(name);
			if (owner == null)
				continue;
			var owned = result.get(owner);
			if (owned == null) {
				owned = [];
				result.set(owner, owned);
			}
			owned.push(name);
		}
		return result;
	}

	/** The program's functions module `state` owns: its own declarations' and those made from other declarations. */
	static function ownedFunctions(build:FrontendBuild, state:ModuleState,
			derived:Map<String, Array<String>>):Array<String> {
		var owners = build.semanticAssembly.owners,
			name = state.name;
		var owned = [for (fn in state.canonicalAllFunctions) if (owners.get(fn.name) == name) fn.name];
		var made = derived.get(name);
		if (made != null)
			for (functionName in made)
				owned.push(functionName);
		return owned;
	}

	/**
	 * Drops what `verdict` found the module no longer holds, with the record of a specialized owner the program no longer has, and
	 * records the prune with the module for the next build (`keepsPrune`) when `count` is the prune's: not for a module the build
	 * changed, whose verdict read what the build typed and invalidated in it, which the next build's does not.
	 */
	static function applyPrune(build:FrontendBuild, name:String, state:ModuleState, verdict:ModulePrune,
			reached:ProgramUnits.ProgramUnitsMark, count:Int):Void {
		var facts = build.context.state.declarationFacts,
			currentSpecializedOwners = build.currentSpecializedOwners,
			typedByName = build.typedByName,
			removed = verdict.removed;
		for (cached in removed) {
			var fn = state.units.typed(cached);
			if (fn == null)
				continue;
			// A specialization the program no longer has keeps no record.
			var owner = fn.physicalOwner;
			if (owner != null && !currentSpecializedOwners.exists(owner)) {
				var unit = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, owner),
					record = facts.unitRecord(unit);
				if (record != null && record.module == name)
					facts.removeUnit(unit);
			}
			// A specialization dropped because nothing in the program asks for it changes for the units outside the program that
			// still do: one that comes back unchanged is typed again, and asks for it again.
			if (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization && fn.physicalOwner == null
				&& !typedByName.exists(cached) && !reached.has(cached)) {
				var unit = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, cached);
				if (unit >= 0)
					facts.changed(unit);
			}
		}
		if (removed.length > 0) {
			state = build.context.state.writableState(name, build.rollbackModules);
			removeCachedFunctions(build.context.state, state, removed);
		}
		if (count < 0)
			return;
		var kept:Array<String> = [];
		for (functionName => unit in state.units.all) {
			var fn = unit.typed;
			if (fn != null && fn.origin != null)
				kept.push(functionName);
		}
		// What `keepsPrune` takes as it is: a prune of a module the build did not change keeps every generated function it holds and
		// gives it the module as owner, and a member of a specialized owner is one.
		if (build.context.options.checkReuse) {
			var given:Map<String, Bool> = [for (functionName in verdict.kept) functionName => true];
			for (functionName => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if ((fn.origin != null) != given.exists(functionName))
					throw new InternalError('--check-reuse: the prune of module "$name" '
						+ (given.exists(functionName) ? "gave" : "did not give") + ' "$functionName" an owner, which '
						+ (fn.origin == null ? "has no origin" : 'is made for "${fn.origin}"'));
				if (fn.physicalOwner != null && fn.origin == null)
					throw new InternalError('--check-reuse: "$functionName" of module "$name" is a member of '
						+ '"${fn.physicalOwner}" without an origin');
			}
		}
		ModuleFunctionEdges.keepPrune(state, count, kept.length == 0 ? null : kept, false);
	}

	/**
	 * `--check-reuse`: what pruning every module of the build afresh finds, over a copy of the owners and the functions each module
	 * owns as the build's functions list them: each module's functions it keeps, and the owners after.
	 */
	static function freshPrune(build:FrontendBuild, called:Map<String, Bool>,
			reached:ProgramUnits.ProgramUnitsMark):FreshPrune {
		var owners = build.semanticAssembly.owners.copy(),
			modules = build.context.state.modules,
			functionNamesByModule:Map<String, Array<String>> = [];
		for (fn in build.semanticAssembly.functions) {
			var owner = owners.get(fn.name);
			if (owner == null)
				continue;
			var owned = functionNamesByModule.get(owner);
			if (owned == null) {
				owned = [];
				functionNamesByModule.set(owner, owned);
			}
			owned.push(fn.name);
		}
		var kept:Map<String, Array<String>> = [];
		for (name in build.names) {
			var state = modules.get(name);
			if (state == null)
				continue;
			var verdict = pruneModule(build, name, state, owners, functionNamesByModule.get(name), called, reached),
				removed:Map<String, Bool> = [for (cached in verdict.removed) cached => true];
			kept.set(name, [for (cached in state.units.typedNames()) if (!removed.exists(cached)) cached]);
		}
		return {kept: kept, owners: owners};
	}

	/** `--check-reuse`: the prune kept in every module the functions a fresh one keeps (`freshPrune`), and gave the same owners. */
	static function checkPrune(build:FrontendBuild, fresh:FreshPrune):Void {
		var modules = build.context.state.modules;
		for (name => expected in fresh.kept) {
			var state = modules.get(name);
			if (state == null)
				throw new InternalError('--check-reuse: the prune lost module "$name"');
			var held = state.units,
				wanted:Map<String, Bool> = [for (cached in expected) cached => true];
			for (cached in expected)
				if (!held.hasTyped(cached))
					throw new InternalError('--check-reuse: the prune dropped "$cached" from module "$name", which a fresh prune keeps');
			for (cached in held.typedNames())
				if (!wanted.exists(cached))
					throw new InternalError('--check-reuse: the prune kept "$cached" in module "$name", which a fresh prune drops');
		}
		var owners = build.semanticAssembly.owners;
		for (functionName => owner in fresh.owners)
			if (owners.get(functionName) != owner)
				throw new InternalError('--check-reuse: the prune gave "$functionName" owner ${owners.get(functionName)}, '
					+ 'where a fresh prune gives $owner');
		for (functionName in owners.keys())
			if (!fresh.owners.exists(functionName))
				throw new InternalError('--check-reuse: the prune gave "$functionName" an owner, where a fresh prune gives none');
	}

	/**
	 * What the prune of one module finds, given `owners` (which it gives the generated functions it keeps) and the functions of the
	 * program's declarations it owns: the cached functions that neither this typing nor a retained owner still accounts for, and the
	 * generated functions it keeps.
	 */
	static function pruneModule(build:FrontendBuild, name:String, state:ModuleState, owners:Map<String, String>,
			ownedFunctions:Null<Array<String>>, calledGeneratedHelpers:Map<String, Bool>,
			readSpecializations:ProgramUnits.ProgramUnitsMark):ModulePrune {
		var generatedByModule = build.semanticAssembly.generatedByModule,
			invalidated = build.semanticAssembly.invalidated,
			typedByName = build.typedByName,
			currentSpecializedOwners = build.currentSpecializedOwners;
		var valid:Map<String, Bool> = [],
			kept:Array<String> = [];
		var selected = build.semanticAssembly.selected;
		// A declaration typed again that gave no function of its own name keeps none from an earlier build: one made generic is
		// typed per call, as specializations named after their type arguments, so a fresh build has no function of its name.
		if (ownedFunctions != null)
			for (functionName in ownedFunctions)
				if (!selected.exists(functionName) || typedByName.exists(functionName))
					valid.set(functionName, true);
		// A helper typed again this build is the copy of the module that asked for it now: an earlier owner's copy is stale.
		for (cached in state.units.typedNames())
			if (calledGeneratedHelpers.exists(cached) && !(typedByName.exists(cached) && owners.get(cached) != name)) {
				valid.set(cached, true);
				owners.set(cached, name);
				kept.push(cached);
			}
		if (generatedByModule.exists(name)) {
			var lambdaNames = generatedByModule.get(name);
			for (lambdaName in lambdaNames.keys())
				// Syntax names do not include capture hashes. If the owner was retyped, only the closures actually
				// produced by that typing can survive; a formerly capture-free closure may now have another name.
				if (!LambdaName.is(lambdaName)
					|| !typedByName.exists(LambdaName.outermost(lambdaName))
					|| typedByName.exists(lambdaName))
					valid.set(lambdaName, true);
		}
		// An unchanged caller can retain a call to a generated specialization.
		// Such bodies are absent from this request's typedNew, but must survive
		// pruning as long as their source origin still exists and is unchanged.
		// "Unchanged" means not semantically invalidated: an origin that is only re-selected because
		// another function in its module changed is retyped, but the callers that were not retyped
		// never request its specializations again, so the cached bodies must stay.
		var retainedSpecializations:Map<String, Bool> = [];
		var hasRetainedSpecializations = false;
		for (cached => unit in state.units.all) {
			var fn = unit.typed;
			if (fn == null)
				continue;
			var origin = fn.origin;
			// A lambda or adapter made inside a specialization names that specialization as its origin. When the
			// specialization was typed again in this request, its old lambdas that were not made again belong to the
			// earlier typing (an edit moved them, so they are named by another offset) and must not outlive it.
			var supersededByRetyping = origin != null && typedByName.exists(origin) && !typedByName.exists(cached);
			var initializedClass = origin == null ? null : compiler.semantic.InitializerUnit.ownerClass(origin);
			var sourceOwner = initializedClass != null
				&& owners.exists(initializedClass + ".new") ? initializedClass + ".new" : origin;
			// Shared helpers may move to another requesting module. Keep only the fresh owner's copy,
			// otherwise assembling cached bodies can resurrect the previous owner's stale IR.
			var supersededOwner = typedByName.exists(cached) && owners.get(cached) != name;
			// Even when the generic origin is unchanged, a specialization can depend on a changed type's
			// representation. Its cached body and optional-value helpers are no longer valid in that case. A specialization is a
			// unit of its own, invalidated by what it read, whatever retyped its generic function. A generic function's specialization
			// also needs a caller that stays.
			var specialization = fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization;
			if (sourceOwner != null && owners.exists(sourceOwner)
				&& (specialization || !invalidated.exists(sourceOwner))
				&& (!specialization || fn.physicalOwner != null || readSpecializations.has(cached))
				&& !supersededOwner
				&& !invalidated.exists(cached) && !supersededByRetyping) {
				valid.set(cached, true);
				owners.set(cached, name);
				kept.push(cached);
				retainedSpecializations.set(cached, true);
				hasRetainedSpecializations = true;
			}
		}
		if (hasRetainedSpecializations) {
			// Retained generated functions own further closures and adapters. Follow
			// that ownership transitively, but never revive children of a retyped body.
			var pending = [for (functionName in retainedSpecializations.keys()) functionName];
			// The functions a function owns, by owner, found once: an origin, or the function a lambda is written in
			// (`LambdaName.enclosing`). Looking for them among all the module's functions for each owner was quadratic.
			var ownedBy:Map<String, Array<String>> = [];
			function ownedFor(owner:String):Array<String> {
				var list = ownedBy.get(owner);
				if (list == null) {
					list = [];
					ownedBy.set(owner, list);
				}
				return list;
			}
			for (nested => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (fn.origin != null)
					ownedFor(fn.origin).push(nested);
				var enclosing = LambdaName.is(nested) ? LambdaName.enclosing(nested) : null;
				if (enclosing != null && enclosing != fn.origin)
					ownedFor(enclosing).push(nested);
			}
			while (pending.length > 0) {
				var parent = pending.pop();
				if (typedByName.exists(parent))
					continue;
				var owned = ownedBy.get(parent);
				if (owned != null)
					for (nested in owned) {
						if (valid.exists(nested) || invalidated.exists(nested))
							continue;
						valid.set(nested, true);
						owners.set(nested, name);
						kept.push(nested);
						pending.push(nested);
					}
			}
		}
		if (build.lowerToIr)
			for (pending in state.units.pendingNames())
				valid.set(pending, true);
		// Kept by the assembly's owners, as the module's other functions are: a module that joins the program only for the helpers
		// it holds (`ProgramUnits`) was not assembled, and keeps none of its constructors.
		for (constructor in state.canonicalConstructors)
			if (owners.get(constructor) == name)
				valid.set(constructor, true);
		// A specialization cannot survive the removal of its physical owner. Its nested generated
		// functions belong to that same retired body, even when its generic source method is unchanged.
		var retired:Map<String, Bool> = [];
		for (cached => unit in state.units.all) {
			var fn = unit.typed;
			if (fn == null)
				continue;
			if (fn.physicalOwner != null && !currentSpecializedOwners.exists(fn.physicalOwner))
				retired.set(cached, true);
		}
		var foundRetired = true;
		while (foundRetired) {
			foundRetired = false;
			for (cached => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (!retired.exists(cached) && fn.origin != null && retired.exists(fn.origin)) {
					retired.set(cached, true);
					foundRetired = true;
				}
			}
		}
		for (cached in retired.keys())
			valid.remove(cached);
		return {removed: [for (cached in state.units.typedNames()) if (!valid.exists(cached)) cached], kept: kept};
	}

	/** Lowers the functions an earlier check-only build typed but did not lower, when this build lowers. */
	static function generatePendingIr(build:FrontendBuild):Void {
		var context = build.context,
			modules = context.state.modules,
			generator = build.generator,
			regenerated = build.regenerated;
		if (build.lowerToIr)
			for (name in build.names) {
				if (!modules.exists(name))
					continue;
				var state = modules.get(name),
					pending = state.units.pendingNames();
				if (pending.length > 0)
					state = context.state.writableState(name, build.rollbackModules);
				for (functionName in pending) {
					checkCancelled(build.token);
					var fn = state.units.typed(functionName);
					if (fn == null)
						throw new InternalError('Pending IR function "$functionName" has no typed function');
					var ir = generator.generateFunction(fn);
					ir = context.state.irGeneration.put(context.state.queries, ir.symbol.id, ir);
					state.units.setIr(functionName, ir);
					keepIrFacts(context, ir);
					ModuleFunctionEdges.changed(state, functionName);
					if (state.units.typedAt(functionName) == 0)
						throw new InternalError('Pending IR function "$functionName" has no typed source revision');
					state.units.setIrPending(functionName, false);
					regenerated.push(functionName);
				}
			}
		build.regenerated = uniqueSorted(regenerated);
		build.irGenerationDoneAt = now();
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

	/**
	 * The IR bodies the program is assembled from, one per cached function name, in name order: the order of the last build's
	 * when the program has the same names (`AssemblyOrder`).
	 */
	static function collectCachedIr(build:FrontendBuild):Void {
		var context = build.context,
			modules = context.state.modules,
			names = build.names,
			order = context.state.assemblyOrder;
		var held:Array<IrFunction> = [];
		for (moduleName in names) {
			var state = modules.get(moduleName);
			if (state != null)
				for (_ => unit in state.units.all) {
					var fn = unit.ir;
					if (fn == null)
						continue;
					held.push(fn);
				}
		}
		var arranged = order.arranged(held, name -> ownedFunction(build, name));
		if (arranged != null) {
			build.cachedNames = order.names;
			build.cached = arranged;
			dropUnusedKeyPathFields(build.typed(), arranged);
			return;
		}
		var cachedNames = [for (fn in held) fn.name];
		cachedNames.sort(Reflect.compare);
		cachedNames = uniqueSorted(cachedNames);
		build.cachedNames = cachedNames;
		var cached = [for (functionName in cachedNames) ownedFunction(build, functionName)];
		order.keep(cached);
		build.cached = cached;
		dropUnusedKeyPathFields(build.typed(), cached);
	}

	/** The IR of function `name` in the module that owns it. */
	static function ownedFunction(build:FrontendBuild, name:String):IrFunction {
		var owner = build.semanticAssembly.owners.get(name);
		if (owner == null)
			throw new InternalError('Cached function "$name" has no source owner');
		var state = build.context.state.modules.get(owner);
		if (state == null)
			throw new InternalError('Cached function "$name" has no source module');
		var fn = state.units.ir(name);
		if (fn == null)
			throw new InternalError('Cached function "$name" has no IR body');
		return fn;
	}

	/**
	 * Whether this compile prints anonymous structures through generated `__string` methods (IrProgramAssembler.anonymousString):
	 * when it has the `__std_string` intrinsic that string conversion lowers to, as every compile configured with the compiler's
	 * intrinsics does.
	 */
	static function printsStructures(context:CompilationContext):Bool
		return context.natives.signatures().exists("__std_string");

	/** The declaration tables, natives and initializers the IR pipeline assembles the program from. */
	static function assembleTables(build:FrontendBuild):Void {
		var context = build.context,
			generator = build.generator,
			typedNew = build.typed();
		var irNatives = context.natives.irNatives(),
			nativeNames:Map<String, Bool> = [for (native in irNatives) native.name => true];
		for (native in IrProgramAssembler.nativesFrom(generator, typedNew)) {
			if (nativeNames.exists(native.name))
				throw new InternalError('Native "${native.name}" is declared more than once');
			nativeNames.set(native.name, true);
			irNatives.push(native);
		}
		build.irNatives = irNatives;
		var instrumentScope = context.instrumentScope();
		build.instrumentScope = instrumentScope;
		if (instrumentScope != null)
			for (native in compiler.ir.tools.IrInstrumentation.natives())
				if (!nativeNames.exists(native.name)) {
					nativeNames.set(native.name, true);
					irNatives.push(native);
				}
		var irCNatives = context.ffi.cNatives(),
			cNativeNames:Map<String, Bool> = [for (native in irCNatives) native.name => true];
		for (native in IrProgramAssembler.cNativesFrom(generator, typedNew))
			if (!cNativeNames.exists(native.name)) {
				cNativeNames.set(native.name, true);
				irCNatives.push(native);
			}
		build.irCNatives = irCNatives;
		// A live HashLink build initializes the fields it adds to running objects (see `IrProgramAssembler.liveInitializersFrom`).
		var hashLink = context.state.backend.hashLink(),
			published = hashLink == null ? null : hashLink.assembler,
			liveInitializers = context.livePatching
				&& !context.isWasmTarget()
				&& published != null
				&& published.isPublished() ? IrProgramAssembler.liveInitializersFrom(generator, typedNew,
				name -> published.publishedObject(name),
				(name, field) -> published.publishedField(name, field)) : [];
		build.objects = programObjects(build);
		build.interfaces = IrProgramAssembler.interfacesFrom(generator, typedNew);
		build.enums = IrProgramAssembler.enumsFrom(generator, typedNew);
		var generationWarnings:Array<compiler.core.Diagnostic> = [];
		var state = context.state, queries = state.queries, generation = state.irGeneration;
		var semantic = state.semanticProgram,
			settledFromStore = build.semanticAssembly.settledFromStore == true;
		if (semantic == null && !settledFromStore)
			throw new compiler.core.InternalError("IR assembly runs after typing, which leaves the semantic program");
		function reuseOrPut(fn:IrFunction):IrFunction {
			if (settledFromStore) {
				var kept = generation.kept(fn.symbol.id);
				if (kept != null)
					return kept;
			}
			return generation.put(queries, fn.symbol.id, fn);
		}
		var oneShotStaticRefs:Null<Map<Int, compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences>> =
			context.options.keepSession ? null : [];
		function refsOf(fn:IrFunction):compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences {
			if (oneShotStaticRefs == null)
				return staticReferencesOf(state, fn);
			var key = fn.symbol.id, cached = oneShotStaticRefs.get(key);
			if (cached == null) {
				cached = compiler.ir.pipeline.StaticInitializationOrder.IrStaticReferences.of(fn);
				oneShotStaticRefs.set(key, cached);
			}
			return cached;
		}
		build.irNatives = compiler.ir.passes.objects.IrTypeDescriptors.withoutUncalled(build.irNatives, build.cached,
			refsOf);
		build.cached = compiler.ir.passes.objects.IrTypeDescriptors.withoutUnreadParameters(build.irNatives,
			build.cached);
		var keptDescriptors = context.options.keepSession ? state.stageMemos.typeDescriptors : null;
		// `Type.getClass`'s and `Type.getEnum`'s natives, when the program calls them: kept while their inputs hold.
		var classOf:Null<compiler.ir.passes.objects.IrTypeDescriptors.ClassOf>;
		if (keptDescriptors != null
			&& keptDescriptors.ofValuesHolds(build.irNatives, build.objects, typedNew, build.cached, build.enums)) {
			if (context.options.checkReuse)
				keptDescriptors.checkOfValues(compiler.ir.passes.objects.IrTypeDescriptors.ofValues(build.irNatives,
					build.objects, () -> IrProgramAssembler.classDeclarations(typedNew),
					() -> IrProgramAssembler.enumDeclarations(typedNew), build.cached, () -> build.enums));
			classOf = keptDescriptors.ofValuesResult(build.irNatives);
			if (classOf != null) {
				build.irNatives = classOf.natives;
				for (fn in classOf.functions)
					build.cached.push(generation.put(queries, fn.symbol.id, fn));
			}
		} else {
			var cachedBeforeClassOf = keptDescriptors == null ? null : build.cached.copy(),
				nativesBeforeClassOf = build.irNatives;
			classOf = compiler.ir.passes.objects.IrTypeDescriptors.ofValues(nativesBeforeClassOf, build.objects,
				() -> IrProgramAssembler.classDeclarations(typedNew),
				() -> IrProgramAssembler.enumDeclarations(typedNew),
				build.cached, () -> build.enums);
			if (classOf != null) {
				build.irNatives = classOf.natives;
				// Made from the program's classes and enums: one made the same is last build's, so its stage memos hold.
				var keptFunctions = [for (fn in classOf.functions) reuseOrPut(fn)];
				for (fn in keptFunctions)
					build.cached.push(fn);
				classOf = {
					natives: classOf.natives,
					functions: keptFunctions,
					declarations: classOf.declarations
				};
			}
			if (keptDescriptors != null && cachedBeforeClassOf != null)
				keptDescriptors.keepOfValues(nativesBeforeClassOf, build.objects, typedNew, cachedBeforeClassOf,
					build.enums, classOf);
		}
		var declarations = semantic == null ? null : semantic.declarations,
			alsoDescribed = classOf == null ? null : classOf.declarations,
			storedDescriptors:Null<Map<String, compiler.types.TypeDescriptorContents.StoredTypeDescriptor>> =
				declarations == null ? [
					for (entry in state.lastBuildTypeDescriptors) entry.name => entry
				] : null,
			descriptors:Array<compiler.types.TypeDescriptorContents>;
		if (declarations != null && keptDescriptors != null
			&& keptDescriptors.describedHolds(declarations, build.cached, refsOf,
			alsoDescribed)) {
			if (context.options.checkReuse)
				keptDescriptors.checkDescribed(compiler.ir.passes.objects.IrTypeDescriptors.described(build.cached,
					name -> compiler.types.TypeDescriptorContents.of(declarations, name),
					refsOf, alsoDescribed));
			descriptors = keptDescriptors.descriptors;
		} else {
			descriptors = compiler.ir.passes.objects.IrTypeDescriptors.described(build.cached,
				declarations != null ? name -> compiler.types.TypeDescriptorContents.of(declarations, name) : name -> {
					var stored = storedDescriptors == null ? null : storedDescriptors.get(name);
					stored == null ? compiler.types.TypeDescriptorContents.empty(name)
						: compiler.types.TypeDescriptorContents.ofStored(stored);
				},
					refsOf, alsoDescribed);
			if (declarations != null && keptDescriptors != null)
				keptDescriptors.keepDescribed(declarations, build.cached, refsOf,
					alsoDescribed, descriptors);
		}
		if (declarations != null)
			state.lastBuildTypeDescriptors = [
				for (desc in descriptors)
					compiler.ir.passes.objects.IrTypeDescriptors.storedDescriptorOf(declarations, desc)
			];
		// A held type's test has an arm per descriptor the program has: kept while its inputs hold.
		var isInstance:Null<{natives:Array<compiler.ir.model.Ir.IrNative>, fn:IrFunction}>;
		if (declarations != null && keptDescriptors != null
			&& keptDescriptors.isInstanceHolds(build.irNatives, descriptors, declarations, generator.profile,
			generator.facts)) {
			if (context.options.checkReuse)
				keptDescriptors.checkIsInstance(compiler.ir.passes.objects.IrTypeDescriptors.isInstance(build.irNatives,
					descriptors, name -> compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations, name),
					generator.typeTest));
			isInstance = keptDescriptors.isInstanceResult(build.irNatives);
			if (isInstance != null) {
				build.irNatives = isInstance.natives;
				build.cached.push(generation.put(queries, isInstance.fn.symbol.id, isInstance.fn));
			}
		} else {
			var nativesBeforeIsInstance = build.irNatives;
			isInstance = compiler.ir.passes.objects.IrTypeDescriptors.isInstance(nativesBeforeIsInstance, descriptors,
				declarations != null ? name -> compiler.ir.passes.objects.IrTypeDescriptors.runtimeType(declarations,
				name) : name -> storedDescriptors == null
				? null : compiler.ir.passes.objects.IrTypeDescriptors.runtimeTypeFromStored(storedDescriptors,
				name),
				generator.typeTest);
			if (isInstance != null) {
				build.irNatives = isInstance.natives;
				var keptFn = reuseOrPut(isInstance.fn);
				build.cached.push(keptFn);
				isInstance = {natives: isInstance.natives, fn: keptFn};
			}
			if (declarations != null && keptDescriptors != null)
				keptDescriptors.keepIsInstance(nativesBeforeIsInstance, descriptors, declarations, generator.profile,
					generator.facts, isInstance);
		}
		build.staticFields = IrProgramAssembler.staticFieldsFrom(generator, typedNew, descriptors);
		var initializers = IrProgramAssembler.staticInitializersFrom(generator, typedNew, build.initializationClasses,
			build.cached, descriptors, generationWarnings, refsOf,
			(name, from, make) -> bootFunction(state, name, from, make, settledFromStore),
			context.options.keepSession ? state.stageMemos.functions : null,
			context.options.keepSession ? state.stageMemos.staticInitialization : null,
			context.options.checkReuse, keptDescriptors).concat(liveInitializers);
		// `__init`, made from names alone, and the live initializers are made every build: one made the same is last build's.
		for (index in 0...initializers.length)
			initializers[index] = reuseOrPut(initializers[index]);
		build.initializers = initializers;
		TypingWarnings.publishGeneration(context, build.names, generationWarnings, build.rollbackModules);
		// The printers made with the objects (`structurePrinter`), for every structure the program has.
		if (printsStructures(context)) {
			// Every object whose `__string` structureObject pointed at a generated printer.
			for (object in build.objects)
				for (method in object.methods)
					if (method.name == "__string"
						&& method.functionName.name == IrProgramAssembler.anonymousStringName(object.name)) {
						var printer = generation.slotOf(method.functionName.id);
						if (!generation.current(queries, printer))
							throw new InternalError('Anonymous structure "${object.name}" has no generated __string');
						build.cached.push(generation.value(printer));
					}
		}
		build.reflectable = IrProgramAssembler.reflectableObjectsFrom(typedNew, build.keptStructures);
	}

	/**
	 * The final IR: assembled and run through `IrPipeline.target`, or the last build's when every pipeline input is equal (see
	 * `PipelineSnapshot`).
	 */
	static function runIrPipeline(build:FrontendBuild):Void {
		build.context.state.storedFunctions.readBy("ir-assembly");
		var context = build.context,
			generator = build.generator,
			cached = build.cached,
			irNatives = build.irNatives,
			irCNatives = build.irCNatives,
			objects = build.objects,
			entryPoint = build.semanticAssembly.entryPoint;
		// A plain build whose pipeline inputs equal the last build's gets that build's final IR: no pass runs. With `--check-reuse`
		// the passes run anyway and the result is compared with the reused one.
		// A build that keeps no session has no next build to give its final IR to, so it records no inputs to match.
		var inputs = context.options.keepSession ? inputsOf(build) : null,
			previousPipeline = context.state.pipelineSnapshot
				?? (context.options.keepSession ? context.state.storedPipelineSnapshot.snapshot() : null),
			reuseMiss = context.livePatching ? "live patching" : previousPipeline == null
				|| inputs == null ? "no earlier build" : previousPipeline.mismatch(inputs, generator.profile),
			matchesPrevious = reuseMiss == null,
			checkingReuse = context.options.checkReuse,
			reusedPipeline:Null<PipelineSnapshot> = matchesPrevious ? previousPipeline : null,
			ir:IrProgram,
			inlinerChanged:Array<String>;
		if (checkingReuse && inputs != null && context.state.compiledOnce && !context.livePatching)
			checkFrontendReuse(build, inputs);
		if (checkingReuse && reusedPipeline != null && inputs != null)
			PipelineSnapshot.checkEqualInputs(reusedPipeline.inputs, inputs, generator.profile);
		build.reuseMiss = reuseMiss;
		build.matchesPrevious = matchesPrevious;
		build.checkingReuse = checkingReuse;
		build.reusedPipeline = reusedPipeline;
		if (reusedPipeline != null && !checkingReuse) {
			ir = reusedPipeline.ir;
			inlinerChanged = [];
			if (context.state.pipelineSnapshot == null && inputs != null && !context.livePatching)
				context.state.pipelineSnapshot = new PipelineSnapshot(inputs, ir, generator.profile);
		} else {
			var canonicalObjects = build.canonicalObjects;
			var meter = context.meterPasses ? new compiler.core.IrPassMeter() : null;
			var assembleInput = cached;
			// On a one-shot plain build, nothing reads the pre-pipeline generated IR after `assemble` consumes it:
			// release `build.cached`, `cached`, and `state.irFunctions` before running the 30 assembly stages so
			// two full copies of the IR are never live at once.
			if (!context.options.keepSession && !context.livePatching && !context.describesRuntimeAbi()) {
				build.cached = [];
				cached = [];
				context.state.releaseGeneratedIr();
			}
			ir = IrProgramAssembler.assemble(generator, assembleInput, irNatives, objects, build.interfaces,
				build.enums, build.staticFields,
				build.initializers, entryPoint, irCNatives, build.reflectable,
				context.state.inlineCache, context.valueArrayTarget(),
				context.exportedFunctions(), context.livePatching ? Live : Plain,
				[for (object in objects) {
					if (object.isValue && object.nativeLayout != null) {
						var canonical = canonicalObjects.get(object.name);
						if (canonical == null)
							throw new InternalError('Missing canonical layout for "${object.name}"');
						canonical;
					} else object;
				}], context.options, meter, context.options.keepSession ? context.state.stageMemos : null,
					context.state.classIds);
			assembleInput = [];
			if (!context.options.keepSession && !context.livePatching) {
				build.objects = [];
				objects = [];
				build.initializers = [];
				build.canonicalObjects = [];
				canonicalObjects = [];
				build.interfaces = [];
				build.enums = [];
				build.staticFields = [];
				build.irNatives = [];
				irNatives = [];
				build.irCNatives = [];
				irCNatives = [];
			}
			// The fingerprints go into the runtime ABI only.
			if (context.describesRuntimeAbi()) {
				var cNativeNames = [for (native in irCNatives) native.name].join(","),
					ownPrints:Map<String, String> = [];
				var memos = context.options.keepSession ? context.state.stageMemos : null;
				for (fn in cached)
					if (PositionalName.is(fn.name))
						ownPrints.set(fn.name, PositionalName.fingerprint(fn, cNativeNames, memos));
				ir.positionalFingerprints = PositionalName.nested(ownPrints);
			}
			if (context.livePatching) {
				var texts:Map<String, String> =
					[for (state in context.state.modules) state.source.path => state.source.text],
					sources = context.sourceAnchors(),
					abi = context.options.keepSession ? context.state.hlFunctions.abi : null,
					found:Map<String, compiler.abi.PositionalName.PositionalPlace> = [];
				for (fn in cached)
					if (PositionalName.is(fn.name)) {
						var place = PositionalName.placeOf(fn, sources, abi == null ? null : abi.places, found),
							parsed = PositionalName.parsePlace(place);
						if (place == null || parsed == null || !texts.exists(parsed.path))
							continue;
						ir.positionalPlaces.set(fn.name, place);
						ir.positionalSources.set(parsed.path, texts.get(parsed.path));
					}
				if (abi != null)
					abi.places = found;
			}
			var semantic = context.state.semanticProgram;
			if (context.livePatching && !context.isWasmTarget() && semantic != null)
				ir.parameterDefaults = name -> parameterDefaults(semantic.signatures.get(name));
			// The passes and their order are `IrPipeline.target`, from the closed enum tag ABI to the frontend verifier.
			var passes = new compiler.ir.pipeline.IrPipelineContext(context.targetProfile(),
				context.valueArrayTarget());
			passes.livePatching = context.livePatching;
			passes.developmentMetadata = context.developmentMetadata;
			passes.sources = context.sourceAnchors();
			passes.reflectable = build.reflectable;
			passes.inlineCache = context.state.inlineCache;
			passes.options = context.options;
			passes.meter = meter;
			passes.instrumentScope = build.instrumentScope;
			// The stages over bodies keep their memos in the session too.
			passes.stageMemos = context.options.keepSession ? context.state.stageMemos : null;
			// The generator's functions are the pipeline's input and only a next build reads them again: a build that keeps no
			// session lets them go while the passes run, which then hold the only copy of the program.
			if (!context.options.keepSession) {
				build.cached = [];
				cached = [];
				context.state.releaseGeneratedIr();
			}
			ir = compiler.ir.pipeline.IrPipeline.target.run(ir, passes);
			if (passes.stageMemos != null) {
				var memos = passes.stageMemos;
				if (ir.functions == memos.runOutputsA || ir.functions == memos.runOutputsB)
					ir.functions = ir.functions.copy();
				memos.releaseRunBuffers();
			}
			if (meter != null)
				for (entry in meter.entries())
					context.irPassCosts.push(entry);
			inlinerChanged = passes.inlinerChanged;
			if (reusedPipeline != null) {
				var difference = PipelineSnapshot.irDifference(reusedPipeline.ir, ir);
				if (difference != null)
					throw new InternalError('--check-reuse: the final IR reused for equal pipeline inputs differs from a fresh run ($difference)');
			}
			// The prune ran early: after the last pass nothing may call what it removed (`IrEntryPrune`).
			if (checkingReuse)
				compiler.ir.analysis.IrEntryPrune.checkRemoved("the pipeline", ir.functions, ir.prunedFunctions);
			if (checkingReuse && context.livePatching && context.state.compiledOnce && !context.isWasmTarget())
				checkLiveAfresh(build, ir);
			context.state.pipelineSnapshot = context.livePatching
				|| inputs == null ? null : new PipelineSnapshot(inputs, ir, generator.profile);
		}
		build.ir = ir;
		build.inlinerChanged = inlinerChanged;
	}

	/**
	 * Regenerating a function's IR does not change it when the typed function is the same: a semantic invalidation regenerates every
	 * function of a module whose declarations moved. Only functions whose final IR differs from the published one, or that were typed
	 * again, need lowering and patching; the rest keep their lowered form.
	 */
	static function selectChangedFunctions(build:FrontendBuild):Void {
		var inlinerChanged = build.inlinerChanged;
		var changedIr:Map<String, Bool> = [for (name in inlinerChanged) name => true],
			retypedNow:Map<String, Bool> = [for (name in build.retyped) name => true],
			present:Null<Map<String, Bool>> = null;
		var regenerated:Array<String> = [];
		for (name in build.regenerated) {
			if (changedIr.exists(name) || retypedNow.exists(name))
				regenerated.push(name);
			else {
				if (present == null)
					present = [for (fn in build.ir.functions) fn.name => true];
				if (!present.exists(name))
					regenerated.push(name);
			}
		}
		var listed:Map<String, Bool> = [for (name in regenerated) name => true];
		for (name in inlinerChanged)
			if (!listed.exists(name)) {
				listed.set(name, true);
				regenerated.push(name);
			}
		regenerated.sort(Reflect.compare);
		build.regenerated = regenerated;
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

	/** What the build gives the IR pipeline (see `PipelineInputs`), with `objects` and `functions` in place of the build's when given. */
	static function inputsOf(build:FrontendBuild, ?objects:Array<IrObject>, ?functions:Array<IrFunction>):PipelineInputs
		return pipelineInputs(build.context, build.generator, build.instrumentScope, functions ?? build.cached,
			build.initializers, build.irNatives, build.irCNatives, objects ?? build.objects, build.interfaces,
			build.enums, build.staticFields, build.semanticAssembly.entryPoint, build.reflectable);

	/**
	 * `--check-reuse` of what the frontend kept from earlier builds (typed bodies, their IR, objects): the frontend run again on the
	 * same sources from a fresh state (`SessionState.freshFromSources`) must give the IR pipeline the same inputs, positions
	 * included. The IR and backend checks recompute from these inputs, so a body kept typed against a declaration's old position
	 * passes them. A live build is not checked: it keeps the layouts and identities of the module it patches, which a fresh state
	 * has not.
	 */
	static function checkFrontendReuse(build:FrontendBuild, inputs:PipelineInputs):Void {
		var fresh = build.context.over(build.context.state.freshFromSources()), freshBuild:Null<FrontendBuild> = null;
		try
			freshBuild = throughTables(fresh, build.entryModule, build.token, [], true, false).build
		catch (error:CompileError)
			throw new InternalError('--check-reuse: the frontend run afresh fails where the warm build passed (${error.message})');
		if (freshBuild == null)
			throw new InternalError("--check-reuse: the frontend run afresh produced no IR tables");
		var freshInputs = inputsOf(freshBuild),
			keptInputs = inputsOf(build),
			difference = PipelineSnapshot.inputsDifference(freshInputs, keptInputs);
		if (difference != null)
			throw new InternalError('--check-reuse: what the frontend kept from earlier builds differs from a fresh frontend run ($difference)');
		PipelineSnapshot.checkEqualInputs(freshInputs, keptInputs, build.generator.profile);
	}

	/**
	 * `--check-reuse` of a live build (docs/design/LIVE_PRUNING.md, "Live `--check-reuse`"): the same tree built from a fresh
	 * state, with the same options and roots, reaches the same functions, each with the same final IR, and stubs the same methods,
	 * whatever the session's memos held. A function first reached many edits after it was generated is then lowered from what a
	 * fresh build makes of it; the backend checks the lowering (`HashLinkBackendSession`). The fresh state starts from the session's
	 * class ids: they are the running module's identity, as its stable function ids are, and the dispatch entries order their
	 * arms by them, so a class added late in the session keeps the id it was given.
	 */
	static function checkLiveAfresh(build:FrontendBuild, ir:IrProgram):Void {
		var state = build.context.state.freshFromSources();
		state.classIds = build.context.state.classIds;
		var fresh = build.context.over(state), freshBuild:Null<FrontendBuild> = null;
		try
			freshBuild = throughTables(fresh, build.entryModule, build.token, [], true, false).build
		catch (error:CompileError)
			throw new InternalError('--check-reuse: the live build run afresh fails where the warm build passed (${error.message})');
		if (freshBuild == null)
			throw new InternalError("--check-reuse: the live build run afresh produced no IR tables");
		runIrPipeline(freshBuild);
		var freshIr = freshBuild.ir;
		var difference = PipelineSnapshot.irDifference(freshIr, ir);
		if (difference == null)
			for (name in ir.stubbedFunctions.keys())
				if (!freshIr.stubbedFunctions.exists(name))
					difference = 'function $name is a stub';
		if (difference != null)
			throw new InternalError('--check-reuse: the live program differs from the one a fresh build of the same tree makes ($difference)');
	}

	/** Everything the IR pipeline reads for this build (see `PipelineInputs`). */
	static function pipelineInputs(context:CompilationContext, generator:IrGenerator,
			instrumentScope:Null<compiler.ir.tools.IrInstrumentation.IrInstrumentationScope>,
			functions:Array<IrFunction>,
			initializers:Array<IrFunction>,
			natives:Array<compiler.ir.model.Ir.IrNative>, cNatives:Array<compiler.ir.model.Ir.IrCNative>,
			objects:Array<IrObject>,
			interfaces:Array<compiler.ir.model.Ir.IrInterface>, enums:Array<compiler.ir.model.Ir.IrEnum>,
			staticFields:Array<compiler.ir.model.Ir.IrStaticField>,
			entryPoint:Null<String>, reflectable:Null<Array<String>>):PipelineInputs {
		var objectNames:Null<Map<String, Bool>> = reflectable == null
			|| reflectable.length == 0 ? null : [for (object in objects) object.name => true];
		// Copies: the passes add to the arrays they are given, and the root compares a next build's tables with these.
		var tables = new IrProgram(entryPoint == null ? "" : entryPoint);
		tables.natives = natives.copy();
		tables.cNatives = cNatives.copy();
		tables.objects = objects.copy();
		tables.interfaces = interfaces.copy();
		tables.enums = enums.copy();
		tables.staticFields = staticFields.copy();
		var environment = [
			"defines:" + context.definesKey(),
			"target:" + Std.string(context.valueArrayTarget()),
			"wasm:" + context.isWasmTarget(),
			"live:" + context.livePatching,
			"development:" + context.developmentMetadata,
			"options:" + context.options.key(),
			"instrument:" + (instrumentScope == null ? "-" : Std.string(instrumentScope)),
			"exports:" + context.exportedFunctions().join(","),
			// Reflection ignores a name that has no object (a typed program can list an empty anonymous type no function uses), and no
			// pass gives such a name an object later.
			"reflectable:"
				+ (reflectable == null ? "-" : objectNames == null ? ""
				: [for (name in reflectable) if (objectNames.exists(name)) name].join(";")),
			"entry:" + entryPoint,
			"profile:" + generator.profile.key()
		].join("\n");
		return {
			functions: functions,
			initializers: initializers,
			tables: tables,
			facts: generator.facts,
			environment: environment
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

	/**
	 * Drops functions of module `state` with what they were typed and lowered to, the structures they met, the objects they made, and
	 * the records of what they read.
	 */
	static function removeCachedFunctions(session:SessionState, state:ModuleState, names:Array<String>):Void
		for (cached in names) {
			state.units.removeFunction(cached);
			state.unindexedBodies.remove(cached);
			state.bodyReferences.remove(cached);
			var facts = session.declarationFacts,
				unit = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, cached),
				record = facts.unitRecord(unit);
			if (record != null && record.module == state.name)
				facts.removeUnit(unit);
			ModuleStructures.set(state, cached, null);
			ModuleFunctionEdges.changed(state, cached);
		}

	/**
	 * A key path literal helper, and the read and write accessors made with it, stay only while a function that stays in the
	 * program uses the literal. The helper is shared and recorded under one origin (the root's constructor), so the origin alone
	 * would keep it after its last user is edited away or removed.
	 */
	static function pruneUnusedKeyPathHelpers(context:CompilationContext, names:Array<String>,
			rollbackModules:Map<String, ModuleState>):Void {
		var used:Map<String, Bool> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.units.anyKeyPathUses())
				for (_ => unit in state.units.all) {
					var literals = unit.keyPathUses;
					if (literals != null)
						for (literal in literals.keys())
							used.set(literal, true);
				}
		}
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var unused = [
				for (cached => unit in state.units.all)
					if (unit.typed != null
					&& StringTools.startsWith(cached, compiler.types.typing.KeyPathTyping.LITERAL_PREFIX)
					&& !used.exists(keyPathLiteralOf(cached))) cached
			];
			if (unused.length > 0)
				removeCachedFunctions(context.state, context.state.writableState(name, rollbackModules), unused);
		}
	}

	/** The literal a helper belongs to: a literal's own name ends in its access kind, an accessor adds one more (`:read` or `:write`). */
	static function keyPathLiteralOf(helper:String):String {
		var accessor = StringTools.endsWith(helper, ":read") || StringTools.endsWith(helper, ":write");
		if (!accessor)
			return helper;
		var base = helper.substr(0, helper.lastIndexOf(":"));
		return StringTools.endsWith(base, ":read") || StringTools.endsWith(base, ":write") ? base : helper;
	}

	static function uniqueSorted(names:Array<String>):Array<String> {
		names.sort(Reflect.compare);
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

	/**
	 * What unchanged cached functions, and the generated functions they call, still take from the previous typed program:
	 * generic owners and the other generated classes (no source declares them) they refer to, and the static fields they read.
	 */
	static function retainedFromPrevious(context:CompilationContext, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>, lowerToIr:Bool):Null<RetainedFromPrevious> {
		var result:Map<String, Bool> = [],
			retainedEnums:Map<String, Bool> = [],
			previous = context.state.typedDeclarations;
		if (previous == null)
			return null;
		// As pruning keeps them (`pruneModule`): not typed again, and neither the helper nor its origin invalidated.
		var helpers:Map<String, compiler.types.TypedAst.TypedFunction> = [],
			facts = context.state.declarationFacts;
		for (module in modules) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name in ModuleFunctionEdges.madeHelpers(state).keys()) {
					var fn = state.units.typed(name);
					if (fn != null && !selected.exists(name) && !invalidated.exists(name)
						&& (fn.origin == null || !invalidated.exists(fn.origin))) {
						var record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
							name));
						if (record != null && record.standalone)
							helpers.set(name, fn);
					}
				}
		}
		// A generic owner specialization is a unit like a helper: the last build's is kept while nothing it read changed since. It
		// is typed as a whole, its methods with it, and each method keeps a record of its own: one of them invalidated (a function
		// specialization it calls was) types the owner again, which asks again for what its methods call.
		var specializations:Map<String, compiler.types.typing.RetainedFromPrevious.OwnerSpecialization> = [],
			kept = context.state.ownerSpecializations;
		function methodInvalidated(entry:compiler.types.TypedAst.TypedClass):Bool {
			for (method in entry.methods)
				if (invalidated.exists(method.name))
					return true;
			return false;
		}
		for (entry in previous.classes)
			if (entry.specializationOrigin != null) {
				var specialization = kept.kept(IrSymbol.of(entry.name).id),
					record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
						entry.name));
				if (specialization != null && specialization.typed == entry && record != null
					&& !invalidated.exists(entry.name) && !methodInvalidated(entry))
					specializations.set(entry.name, specialization);
			}
		// A generated class is named as one (`ModuleFunctionEdges.generatedTypeName`): a source declaration removed by this edit is
		// absent from the new program too, and is not one.
		var known:Map<String, Bool> = [
			for (entry in previous.classes)
				if (entry.specializationOrigin != null
				|| ModuleFunctionEdges.generatedTypeName(entry.name)) entry.name => true
		],
			knownEnums:Map<String, Bool> = [
				for (entry in previous.enums)
					if (entry.specializationOrigin != null) entry.name => true
			];
		if (Maps.isEmpty(known) && Maps.isEmpty(knownEnums))
			return {
				declarations: previous,
				classes: result,
				enums: retainedEnums,
				helpers: helpers,
				specializations: specializations
			};
		// A type-only request has no complete IR graph to inspect.
		if (!lowerToIr)
			return {
				declarations: previous,
				classes: known,
				enums: knownEnums,
				helpers: helpers,
				specializations: specializations
			};
		if (context.options.checkReuse)
			for (names in [known, knownEnums])
				for (name in names.keys())
					if (!ModuleFunctionEdges.generatedTypeName(name))
						throw new InternalError('generated type "$name" is not named as one');
		// Every function that stays in the program counts, not only those a source function reaches: later IR passes rewrite
		// the cached bodies (a call to a key path helper is inlined into its callers), so the helpers and generated bodies
		// left behind are the ones that still name the classes and static fields they need. The methods of a generated class
		// and the helpers of an enum specialization are the exception: they name their own type, so they count only once
		// something else retains it. So is a generic function's specialization, with what was made inside it: it stays only
		// while a caller that stays asks for it (`programUnits`), so it counts once the record of a unit that is kept
		// names it. A function that belongs to none of these and names no generated type has nothing to retain, so only the
		// functions a module's edges list are read (`ModuleFunctionEdges`).
		var membersByOwner:Map<String, Array<RetentionEntry>> = [],
			membersByEnum:Map<String, Array<RetentionEntry>> = [],
			membersBySpecialization:Map<String, Array<RetentionEntry>> = [],
			enumsByHash:Map<String, String> = [];
		function addMember(table:Map<String, Array<RetentionEntry>>, owner:String, member:RetentionEntry):Void {
			var members = table.get(owner);
			if (members == null) {
				members = [];
				table.set(owner, members);
			}
			members.push(member);
		}
		for (name in knownEnums.keys()) {
			var hash = EnumRuntimeType.specializationHash(name);
			if (hash != null)
				enumsByHash.set(hash, name);
		}
		var anySelected = !Maps.isEmpty(selected),
			calledAgain = helpersMadeAgain(context.state, modules, selected, invalidated, owners);
		var pending:Array<RetentionEntry> = [];
		for (module in modules) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name => entry in ModuleFunctionEdges.retention(state, context.state.unitIrFacts)) {
					if (anySelected && typedAgainIn(state, selected, name))
						continue;
					var helperOf = entry.enumHash == null ? null : enumsByHash.get(entry.enumHash);
					if (entry.owner != null)
						addMember(membersByOwner, entry.owner, entry);
					else if (helperOf != null)
						addMember(membersByEnum, helperOf, entry);
					else if (entry.specialization != null)
						addMember(membersBySpecialization, entry.specialization, entry);
					else if (entry.mentions != null && (!calledAgain.exists(name) || calledAgain.get(name)))
						pending.push(entry);
				}
		}
		var reachedUnits:Map<String, Bool> = [];
		function reach(record:Null<compiler.semantic.DeclarationFacts.UnitReads>):Void {
			var asked = record == null ? null : record.specializations;
			if (asked != null)
				for (fact in asked) {
					var unit = facts.name(fact);
					if (reachedUnits.exists(unit))
						continue;
					reachedUnits.set(unit, true);
					var members = membersBySpecialization.get(unit);
					if (members != null)
						for (member in members)
							pending.push(member);
					reach(facts.unitRecord(fact));
				}
		}
		function reachFrom(unit:String):Void
			reach(facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, unit)));
		// The kept units ask for the specializations their records name: a unit typed again asks while it is typed, a
		// specialization or a specialized owner's member only once it is reached, and a function its module no longer declares
		// not at all.
		var inBuild:Map<String, Bool> = [for (module in modules) module => true];
		for (id in 0...facts.resultLimit) {
			var record = facts.unitRecord(id);
			if (record == null || record.specializations == null || !inBuild.exists(record.module))
				continue;
			var unit = facts.name(id),
				holder = context.state.modules.get(record.module),
				fn = holder == null ? null : holder.units.typed(unit);
			if (selected.exists(unit) || invalidated.exists(unit)
				|| compiler.semantic.GeneratedNames.isOwnerSpecialization(unit)
				|| fn != null && (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization
				|| fn.originKind == null && !owners.exists(unit)))
				continue;
			reach(record);
		}
		function retain(className:String):Void {
			if (result.exists(className))
				return;
			result.set(className, true);
			var members = membersByOwner.get(className);
			if (members != null)
				for (member in members)
					pending.push(member);
			reachFrom(className);
		}
		function retainEnum(enumName:String):Void {
			if (retainedEnums.exists(enumName))
				return;
			retainedEnums.set(enumName, true);
			var members = membersByEnum.get(enumName);
			if (members != null)
				for (member in members)
					pending.push(member);
		}
		while (true) {
			var entry = pending.pop();
			if (entry == null)
				break;
			// A specialized owner's member asks for what its body calls once the owner is retained.
			if (entry.owner != null)
				reachFrom(entry.name);
			var named = entry.mentions;
			if (named == null)
				continue;
			for (target in named.classes)
				if (known.exists(target))
					retain(target);
			for (target in named.enums)
				if (knownEnums.exists(target))
					retainEnum(target);
		}
		return {
			declarations: previous,
			classes: result,
			enums: retainedEnums,
			helpers: helpers,
			specializations: specializations
		};
	}

	/**
	 * The helpers made for a function this build types again, directly or for such a helper, each with whether it still counts
	 * for `retainedFromPrevious`. Typing the function makes the helper again if it still asks for it, and asks then for what the
	 * helper names; otherwise the prune keeps the helper only for a unit that stays and asked for it (`ProgramUnits`, after typing),
	 * which before typing `ModuleFunctionEdges.stillCalled` estimates from the calls, so only then does it count before typing. A helper is held by the module of its origin, so only
	 * the modules of the functions typed again are read.
	 */
	static function helpersMadeAgain(session:SessionState, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>):Map<String, Bool> {
		var result:Map<String, Bool> = [], holders:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var module = owners.get(name) ?? initializerModule(name, owners);
			if (module != null)
				holders.set(module, true);
		}
		for (module in holders.keys()) {
			var state = session.modules.get(module);
			if (state == null)
				continue;
			function madeAgain(fn:compiler.types.TypedAst.TypedFunction):Bool {
				var origin = fn.origin;
				if (fn.originKind != compiler.types.TypedAst.FunctionOriginKind.Helper || origin == null)
					return false;
				if (typedAgainIn(state, selected, origin))
					return true;
				var parent = state.units.typed(origin);
				return parent != null && madeAgain(parent);
			}
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (madeAgain(fn))
					result.set(name, false);
			}
		}
		if (!Maps.isEmpty(result)) {
			var called = ModuleFunctionEdges.stillCalled(session.modules, modules.copy(),
				(holder, name) -> typedAgainIn(holder, selected, name), owners, invalidated, session.declarationFacts,
				session.unitIrFacts);
			for (name in called.keys())
				if (result.exists(name))
					result.set(name, true);
		}
		return result;
	}

	/**
	 * Whether `name`, a function `state` holds, is typed again before retention's question is answered: it is selected, or it is
	 * made with a body that is (a dispatch entry, a lambda), so that what it names is asked for while that body is typed.
	 */
	static function typedAgainIn(state:ModuleState, selected:Map<String, Bool>, name:String):Bool {
		if (selected.exists(name))
			return true;
		var target = compiler.types.typing.DefaultArguments.dispatchTarget(name);
		if (target != null)
			return typedAgainIn(state, selected, target);
		var fn = state.units.typed(name);
		return fn != null && fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Lambda && fn.origin != null
			&& typedAgainIn(state, selected, fn.origin);
	}

	/** Whether two functions name the same classes and enums, in the same order. */
	public static function sameTypeMentions(left:TypeMentions, right:TypeMentions):Bool
		return compiler.ir.model.Ir.IrObjectTools.sameNames(left.classes, right.classes)
			&& compiler.ir.model.Ir.IrObjectTools.sameNames(left.enums, right.enums);

	/**
	 * The classes and specialized-enum candidates `fn` names in its signature, values, type values and globals, each
	 * once: what `retainedFromPrevious` reads of a function, through the edges of its module (`ModuleFunctionEdges`), which
	 * read it once per change of the function.
	 */
	public static function typeMentions(fn:IrFunction):TypeMentions {
		var names:TypeMentions = {classes: [], enums: []};
		function add(mention:String):Void
			if (names.classes.indexOf(mention) < 0)
				names.classes.push(mention);
		function addEnum(mention:String):Void
			if (names.enums.indexOf(mention) < 0)
				names.enums.push(mention);
		function visitType(type:IrType):Void
			switch type {
				case Obj(name):
					add(name);
				case Enum(name):
					addEnum(name);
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
		var body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				var output = body.output(row);
				if (output.exists())
					visitType(body.valueType(output));
				for (index in 0...body.operandCount(row))
					visitType(body.valueType(body.operand(row, index)));
				switch body.opcode(row) {
					case compiler.ir.model.IrOpcode.TypeValue:
						visitType(IrTypeIds.type(body.aux(row)));
					case compiler.ir.model.IrOpcode.GlobalGet, compiler.ir.model.IrOpcode.GlobalSet:
						var field = body.symbol(row).name, separator = field.lastIndexOf(".");
						if (separator > 0)
							add(field.substr(0, separator));
					default:
				}
				row = body.nextRow(row);
			}
		}
		return names;
	}

	/**
	 * A key path cache holds one static field for each key path literal that is in the program. Which literals stay is known
	 * only once the unused helpers are pruned, so the fields are settled here and a cache carried from the previous program
	 * does not keep a field for a path nothing reads any more.
	 */
	static function dropUnusedKeyPathFields(typed:TypedProgram, functions:Array<IrFunction>):Void {
		var hasCacheClass = false;
		for (entry in typed.classes)
			if (entry.name.indexOf(compiler.types.typing.KeyPathRuntime.CACHE_SEPARATOR) >= 0) {
				hasCacheClass = true;
				break;
			}
		if (!hasCacheClass)
			return;
		var read:Map<String, Bool> = [];
		for (fn in functions)
			if (StringTools.startsWith(fn.name, compiler.types.typing.KeyPathTyping.LITERAL_PREFIX))
				{
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == compiler.ir.model.IrOpcode.GlobalGet)
						read.set(body.symbol(row).name, true);
			}
		var kept:Array<compiler.types.TypedAst.TypedClass> = [];
		for (entry in typed.classes) {
			if (entry.name.indexOf(compiler.types.typing.KeyPathRuntime.CACHE_SEPARATOR) < 0) {
				kept.push(entry);
				continue;
			}
			var fields = [
				for (field in entry.fields)
					if (!field.isStatic || read.exists(entry.name + "." + field.name)) field
			];
			if (fields.length == 0)
				continue;
			kept.push(fields.length == entry.fields.length ? entry : {
				name: entry.name,
				genericParameters: entry.genericParameters,
				isValue: entry.isValue,
				isFlat: entry.isFlat,
				isPortable: entry.isPortable,
				isNativeValue: entry.isNativeValue,
				nativeLayouts: entry.nativeLayouts,
				base: entry.base,
				interfaces: entry.interfaces,
				fields: fields,
				methods: entry.methods,
				span: entry.span
			});
		}
		typed.classes.splice(0, typed.classes.length);
		for (entry in kept)
			typed.classes.push(entry);
	}

	/** The names of the helpers the typer generates, by what they implement (equality, hash, enum methods, flags, raw values, key paths). */
	static final helperPrefixes = [
		compiler.types.typing.ValueEqualityGenerator.PREFIX,
		compiler.types.typing.EnumEqualityGenerator.EQUALS_PREFIX,
		compiler.types.typing.EnumEqualityGenerator.REFLECTIVE_PREFIX,
		compiler.types.typing.HashGenerator.HASH_PREFIX,
		compiler.types.typing.CompareGenerator.COMPARE_PREFIX,
		compiler.types.typing.EnumConformanceMethods.PREFIX,
		compiler.types.typing.FlagsGenerator.PREFIX,
		compiler.types.typing.RawEnumGenerator.PREFIX,
		compiler.types.typing.KeyPathTyping.HELPER_PREFIX
	];

	/**
	 * Check mode, at publication: every call of a generated helper in a function of the program names a function the program holds. A helper dropped with
	 * its first requester while another function still calls it would otherwise surface as an unknown call when the IR is verified, or not at all.
	 */
	static function checkHelperCalls(modules:Map<String, compiler.modules.ModuleState>, names:Array<String>):Void {
		var held:Map<String, Bool> = [];
		for (name in names) {
			var state = modules.get(name);
			if (state != null) {
				// An analysis (no IR) holds typed functions only; a build holds both.
				for (cached => unit in state.units.all)
					if (unit.typed != null || unit.ir != null)
						held.set(cached, true);
			}
		}
		for (name in names) {
			var state = modules.get(name);
			if (state == null)
				continue;
			for (cached => unit in state.units.all) {
				var body = unit.ir;
				if (body == null)
					continue;
				// An analysis retypes a function without lowering it again: until it is, the body kept is the old one, which is not the program.
				if (state.units.irPending(cached))
					continue;
				var rows = body.encodedBody();
				for (row in rows.rows()) {
					if (rows.opcode(row) != compiler.ir.model.IrOpcode.Call)
						continue;
					var callee = rows.symbol(row).name;
					if (held.exists(callee))
						continue;
					for (prefix in helperPrefixes)
						if (StringTools.startsWith(callee, prefix))
							throw new InternalError('generated helper "$callee" is called by "$cached" but the program holds no such function');
				}
			}
		}
	}

	/** The functions `fn` calls, each once, in the order it first calls them. */
	public static function callsIn(fn:IrFunction):Array<String> {
		var found:Array<String> = [], body = fn.encodedBody();
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == compiler.ir.model.IrOpcode.Call) {
					var callee = body.symbol(row).name;
					if (found.indexOf(callee) < 0)
						found.push(callee);
				}
				row = body.nextRow(row);
			}
		}
		return found;
	}

	/** Body-only semantic reuse keeps every previous declaration, so it is valid only for an identical declaration set. */
	static function sameDeclarations(previous:AstProgram, current:AstProgram):Bool {
		// Structural type signatures ignore field order and metadata, which the codec reads from the declaration.
		if (previous.aliases.length != current.aliases.length)
			return false;
		for (index in 0...current.aliases.length)
			if (previous.aliases[index] != current.aliases[index]
				&& !compiler.syntax.CanonicalDigest.sameAliases(previous.aliases[index], current.aliases[index],
				PositionsCount.Ignored))
				return false;
		return sameNames([for (decl in previous.enums) decl.name], [for (decl in current.enums) decl.name])
			&& sameNames([for (decl in previous.abstracts) decl.name], [for (decl in current.abstracts) decl.name])
			&& sameNames([for (decl in previous.abstracts) if (decl.values != null) decl.name],
			[for (decl in current.abstracts) if (decl.values != null) decl.name])
			&& sameNames([for (decl in previous.interfaces) decl.name], [for (decl in current.interfaces) decl.name])
			&& sameNames([for (decl in previous.classes) decl.name], [for (decl in current.classes) decl.name])
			&& sameNames([for (decl in previous.functions) decl.name], [for (decl in current.functions) decl.name]);
	}

	static function sameNames(previous:Array<String>, current:Array<String>):Bool {
		if (previous.length != current.length)
			return false;
		var known = [for (name in previous) name => true];
		for (name in current)
			if (!known.exists(name))
				return false;
		return true;
	}

	/**
	 * The program's objects, by name: every object has an owner, and is the program's while its owner is. A class or structure of
	 * the typed program gives its own, made this build (`publishObjects`), and so does a structure a kept unit met
	 * (`publishKeptStructures`); a function of the program's modules gives those its typing
	 * made, kept with it in its module while it is held (`ModuleUnit.made`), and gone with it.
	 */
	static function programObjects(build:FrontendBuild):Array<IrObject> {
		var byName:Map<String, IrObject> = [for (object in build.declaredObjects) object.name => object],
			modules = build.context.state.modules;
		build.declaredObjects = null;
		var closureObjects = build.closureObjects;
		if (closureObjects != null) {
			build.closureObjects = null;
			for (object in closureObjects)
				byName.set(object.name, object);
		} else {
			for (name in build.names) {
				var state = modules.get(name);
				if (state != null && state.units.anyMade())
					for (_ => unit in state.units.all) {
						var made = unit.made;
						if (made != null)
							for (object in made)
								byName.set(object.name, object);
					}
			}
		}
		var names = [for (name in byName.keys()) name];
		names.sort(Reflect.compare);
		return [for (name in names) byName.get(name)];
	}

	/** The literal defaults of the optional parameters of a function declared as `signature` (`IrProgram.parameterDefaults`). */
	static function parameterDefaults(signature:Null<compiler.syntax.Ast.AstFunction>):Null<Map<String, compiler.ir.model.Ir.IrDefault>> {
		if (signature == null)
			return null;
		var defaults:Map<String, compiler.ir.model.Ir.IrDefault> = [];
		for (argument in signature.arguments) {
			var value = argument.defaultValue;
			var literal:Null<compiler.ir.model.Ir.IrDefault> = value == null
				? (argument.optional ? NullDefault : null) : switch value {
					case IntegerLiteral(number, _) | HexBitsLiteral(number, _): IntDefault(number);
					case FloatLiteral(number, _): FloatDefault(number);
					case BoolLiteral(flag, _): BoolDefault(flag);
					case NullLiteral(_): NullDefault;
					default: null;
				};
			if (literal != null)
				defaults.set(argument.name, literal);
		}
		return !Maps.isEmpty(defaults) ? defaults : null;
	}

	/**
	 * A lambda is retyped, kept and owned with the function it is written in, which it records as its origin; invalidation
	 * relies on that and would skip a lambda that did not. So the two must agree: a function named like a lambda is a
	 * `Lambda` with an origin, and nothing else is.
	 */
	static function checkLambdaOrigin(fn:compiler.types.TypedAst.TypedFunction):Void {
		var named = LambdaName.is(fn.name),
			kind = fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Lambda;
		if (named != kind || (kind && fn.origin == null))
			throw new InternalError('Typed function "${fn.name}" disagrees about being a lambda: named like one: $named, origin kind lambda: $kind, origin: ${fn.origin}');
	}

	static function resolveFunctionModule(fn:compiler.types.TypedAst.TypedFunction, owners:Map<String, String>,
			typedByName:Map<String, compiler.types.TypedAst.TypedFunction>, visiting:Null<Map<String, Bool>>,
			?classes:Array<compiler.types.TypedAst.TypedClass>):String {
		var existing = owners.get(fn.name);
		if (existing != null)
			return existing;
		if (visiting != null && visiting.exists(fn.name))
			throw new InternalError('Cyclic generated-function ownership involving "${fn.name}"');
		var origin = fn.origin;
		if (origin == null)
			throw new InternalError('No source module owns typed function "${fn.name}" (origin: ${fn.origin})');
		var module:String;
		var originOwner = owners.get(origin);
		if (originOwner != null)
			module = originOwner;
		else {
			var initOwner = initializerModule(origin, owners),
				originFn = initOwner == null ? typedByName.get(origin) : null;
			// A helper kept as it is can have been made for a method of a class no source declares that the build carries without
			// typing it (an enum's interface adapter): its module is that method's.
			if (initOwner == null && originFn == null && classes != null)
				originFn = carriedMethod(classes, origin);
			if (initOwner != null)
				module = initOwner;
			else if (originFn != null) {
				var active = visiting ?? new Map<String, Bool>();
				active.set(fn.name, true);
				module = resolveFunctionModule(originFn, owners, typedByName, active, classes);
				active.remove(fn.name);
			} else
				throw new InternalError('No source module owns typed function "${fn.name}" (origin: ${fn.origin})');
		}
		owners.set(fn.name, module);
		return module;
	}

	static function carriedMethod(classes:Array<compiler.types.TypedAst.TypedClass>,
			name:String):Null<compiler.types.TypedAst.TypedFunction> {
		var owner = compiler.core.QualifiedName.parentOrEmpty(name);
		for (classDecl in classes)
			if (classDecl.name == owner)
				for (method in classDecl.methods)
					if (method.name == name)
						return method;
		return null;
	}

	/** Field initializers are pseudo-bodies owned by the declaring class module. */
	static function initializerModule(name:String, owners:Map<String, String>):Null<String> {
		var className = compiler.semantic.InitializerUnit.ownerClass(name);
		return className == null ? null : owners.get(className + ".new");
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
			parts.push('${stage.name}=${Math.round(stage.ms)}ms/${Math.round(a.bytes / 1048576.0)}MB/${Math.round(a.count / 1000.0)}k/${Std.int(a.collections)}gc(${Math.round(a.markMicros / 1000.0)}ms)');
		}
		parts.push('parse-within=${Math.round(parseMs)}ms/${Math.round(parseBytes / 1048576.0)}MB/${Math.round(parseCount / 1000.0)}k');
		return parts.join(" ");
	}

	/**
	 * Every module typing called into without the source naming it was in the graph before anything was typed (`RuntimeType`
	 * declares them; `seedRuntimeModules` and `ModuleAnalyzer.addTypeDependencies` add them). A module missing here is a typer
	 * rule whose module `RuntimeType` does not declare: fail, naming it, and compile nothing typed without it.
	 */
	static function checkTypedRuntimeDependencies(context:CompilationContext, dependencies:Array<{
		var functionName:String;
		var target:String;
	}>, names:Array<String>):Void {
		var program = [for (name in names) name => true];
		for (dependency in dependencies) {
			if (!compiler.runtime.RuntimeType.isTypedDependency(dependency.target))
				throw new InternalError('Typing made "${dependency.functionName}" call "${dependency.target}", which RuntimeType does not declare, so the graph does not add it');
			// Only targets without native dynamic objects (Wasm) call the stdlib's class; elsewhere the dependency is unused.
			if (dependency.target == StdlibNames.DYNAMIC_OBJECT && !context.isWasmTarget())
				continue;
			var module = context.moduleAnalyzer.loadSourceModuleDependency(dependency.target);
			if (module == null || !program.exists(module))
				throw new InternalError('Module "${dependency.target}", which typing made "${dependency.functionName}" call, is not in the program');
		}
	}

	static function indexTypedInitializers(context:CompilationContext, typed:TypedProgram,
			reindexedModules:Map<String, Bool>):Void {
		var models = modelsByClass(context, reindexedModules);
		for (classDecl in typed.classes) {
			var owning = models.get(classDecl.name);
			if (owning != null)
				for (model in owning)
					for (field in classDecl.fields)
						if (field.initializer != null)
							model.index.indexTypedInitializer(classDecl.name + "." + field.name, field.type,
								field.initializer,
								context.state.semanticWorkspace.resolveSymbolId,
								context.state.semanticWorkspace.resolveEnumCaseId);
		}
	}

	/** The semantic models of `modules`, by the qualified name of each class they declare: looked up per class, not searched. */
	static function modelsByClass(context:CompilationContext,
			modules:Map<String, Bool>):Map<String, Array<compiler.semantic.SemanticModel>> {
		var result:Map<String, Array<compiler.semantic.SemanticModel>> = [];
		for (module in modules.keys()) {
			var state = context.state.modules.get(module),
				model = state == null ? null : state.semanticModel;
			if (model == null)
				continue;
			for (classDecl in model.program.classes) {
				var name = ModuleCanonicalizer.typePath(module, model.program.packageName, classDecl.name,
					classDecl.visibility),
					owning = result.get(name);
				if (owning == null)
					result.set(name, [model]);
				else if (owning.indexOf(model) < 0)
					owning.push(model);
			}
		}
		return result;
	}
}
