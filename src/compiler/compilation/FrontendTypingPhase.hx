package compiler.compilation;

import compiler.core.HostEnv;
import compiler.compilation.LoweringFacts.OwnerReader;
import compiler.core.ErrorStream;
import compiler.semantic.UnitKind;
import compiler.compilation.FrontendCompilation.FrontendBuild;
import compiler.compilation.ModuleFunctionEdges.RetentionEntry;
import compiler.compilation.RetentionDemand.RetentionGroup;
import compiler.compilation.RetentionDemand.RetentionScan;
import compiler.core.AllocationMeter;
import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.PeakProbe;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.QualifiedName;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.IrSymbol;
import compiler.ir.pipeline.IrProgramInitializers;
import compiler.ir.gen.IrGenerator;
import compiler.modules.ModuleState;
import compiler.semantic.LambdaName;
import compiler.semantic.ModuleCanonicalizer;
import compiler.semantic.SemanticProgram;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.CanonicalDigest.PositionsCount;
import compiler.types.Typer.TypingRequest;
import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.Typer;
import compiler.types.typing.RetainedFromPrevious;
import compiler.types.typing.RetainedFromPrevious.OwnerSpecialization;
import compiler.types.typing.TypingFailure;
import compiler.types.typing.enums.EnumRuntimeType;
import std.time.Clock;

/** Pre-computed line starts, ends and texts of one `SourceFile`, built once per file during `carryTolerated`. */
private typedef SourceLineIndex = {
	final file:compiler.core.Source.SourceFile;
	final starts:Array<Int>;
	final ends:Array<Int>;
	final texts:Array<String>;
	final byText:Map<String, Array<Int>>;
}

private typedef RetentionHelperEntry = {
	final symbol:SymbolId;
	final fn:compiler.types.TypedAst.TypedFunction;
}

private typedef ModuleRetentionSummary = {
	final helpers:Array<RetentionHelperEntry>;
	final rootEntries:Array<RetentionEntry>;
	final ownerKeys:Array<SymbolId>;
	final enumKeys:Array<SymbolId>;
	final specKeys:Array<SymbolId>;
	final rootClasses:Array<SymbolId>;
	final rootEnums:Array<SymbolId>;
	final specUnitIds:Array<Int>;
	final rootSpecs:Array<Int>;
}

/**
 * Incremental cache for `FrontendTypingPhase.retainedFromPrevious`: holds per-module helper/retention summaries and
 * reference-counted root retained generated types across warm builds, refreshing modules whose state or unit table changed.
 */
class RetentionCache {
	public var declarations:compiler.types.TypedDeclarations;
	public final declarationsChangedAt:Int;
	public final moduleOrder:Array<String>;
	public var specializedClasses:Array<compiler.types.TypedAst.TypedClass>;
	public final known:Map<String, Bool>;
	public final knownCount:Int;
	public final knownEnums:Map<String, Bool>;
	public final knownEnumCount:Int;
	public final enumsByHash:SymbolMap<String>;
	/** A module added during a build can receive its generated functions after it was indexed, in place. */
	public final moduleStates:SymbolMap<{state:ModuleState, unitsVersion:Int, recordsVersion:Int}> = new SymbolMap();
	public final summaries:SymbolMap<ModuleRetentionSummary> = new SymbolMap();
	public final allHelpers:SymbolMap<compiler.types.TypedAst.TypedFunction> = new SymbolMap();
	public final rootClassCounts:SymbolMap<Int> = new SymbolMap();
	public final rootEnumCounts:SymbolMap<Int> = new SymbolMap();
	public final rootSpecCounts:Map<Int, Int> = [];
	public final membersByOwner:SymbolMap<SymbolMap<Array<RetentionEntry>>> = new SymbolMap();
	public final membersByEnum:SymbolMap<SymbolMap<Array<RetentionEntry>>> = new SymbolMap();
	public final membersBySpecialization:SymbolMap<SymbolMap<Array<RetentionEntry>>> = new SymbolMap();
	public final helperCallsByModule:Map<String, ModuleFunctionEdges.ModuleHelperCalls> = [];
	/** `moduleOrder`'s names, interned once. */
	public final moduleSymbols:Array<SymbolId>;
	/** Dropped when a module it does not leave out is indexed again. */
	public var baseline:Null<RetentionDemand.RetentionBaseline> = null;

	public function new(declarations:compiler.types.TypedDeclarations, declarationsChangedAt:Int,
			moduleOrder:Array<String>,
			specializedClasses:Array<compiler.types.TypedAst.TypedClass>, known:Map<String, Bool>, knownCount:Int,
			knownEnums:Map<String, Bool>, knownEnumCount:Int, enumsByHash:SymbolMap<String>) {
		this.declarations = declarations;
		this.declarationsChangedAt = declarationsChangedAt;
		this.moduleOrder = moduleOrder;
		moduleSymbols = [for (module in moduleOrder) SymbolTable.intern(module)];
		this.specializedClasses = specializedClasses;
		this.known = known;
		this.knownCount = knownCount;
		this.knownEnums = knownEnums;
		this.knownEnumCount = knownEnumCount;
		this.enumsByHash = enumsByHash;
	}
}

/** Incremental per-module cache for `FrontendTypingPhase.collectAllOpenedStructures`. */
class OpenedStructuresCache {
	public final moduleOrder:Array<String>;
	public final moduleVersions:SymbolMap<Int> = new SymbolMap();
	public final moduleEntries:SymbolMap<Array<String>> = new SymbolMap();
	public final rawCounts:Map<String, Int> = [];
	public var lastTypedOpenKeys:Array<String> = [];
	public var lastResult:Map<String, Bool> = [];
	public var dirtyResult = true;

	public function new(moduleOrder:Array<String>) {
		this.moduleOrder = moduleOrder;
	}
}

/**
 * Typing phase of the frontend: semantic analysis reuse and lazy/settled store restoration,
 * program typing, retained generated types from previous builds, tolerated diagnostics relocation,
 * and semantic index rebuilding / recovery indexing.
 */
class FrontendTypingPhase {
	/**
	 * Semantic analysis (or the previous build's, with the new bodies, when no declaration changed) and typing of the selected
	 * functions. A compile error is recorded on the module it names before it propagates.
	 */
	public static function typeProgram(build:FrontendBuild, retention:BuildRetentionPolicy):Void {
		var context = build.context,
			names = build.names,
			semanticAssembly = build.semanticAssembly,
			canonicalProgram = semanticAssembly.canonicalProgram,
			selected = semanticAssembly.selected,
			syntaxResolutions = semanticAssembly.syntaxResolutions;
		semanticAssembly.syntaxResolutions = null;
		var retentionSelected = selected;
		if (build.indexSemantics || context.readsBodies) {
			retentionSelected = selected.copy();
			selectReleasedIndexedBodies(build, selected);
		}
		// Also by a build or check after an editor's analysis kept a program: nothing else types those bodies again.
		FailedBodies.select(build, selected);
		selectDeferredBodies(build, selected);
		if (retentionSelected != selected) {
			FailedBodies.select(build, retentionSelected);
			selectDeferredBodies(build, retentionSelected);
		}
		build.allocationAfterAnalysis = build.allocationAfterSemantic;
		build.analysisDoneAt = build.frontendDoneAt;
		build.typingDoneAt = build.frontendDoneAt;
		build.allocationAfterProgramTyping = build.allocationAfterSemantic;
		build.runtimeDependencies = [];
		var toleratedFrom:Null<SemanticProgram> = null;
		try {
			checkCancelled(build.token);
			var previousSemantic = context.state.semanticProgram;
			var canReuseSemantic = previousSemantic != null
				&& !previousSemantic.isLazy
				&& previousSemantic.declarations.revision == previousSemantic.declarationsRevision
				&& previousSemantic.sameTolerance(context.tolerateUnresolved)
				&& context.state.declarationFacts.declarationsChangedAt <= context.state.semanticProgramAt
				&& keepsDeclarationNames(previousSemantic, canonicalProgram, semanticAssembly.canonicalDelta,
				context.options.checkReuse);
			var semantic:SemanticProgram, leftOut = leftOutDeclarations(context, names);
			// What each unit typed now reads is recorded while it is typed, and published with it (`publishUnitReads`); a compile
			// that keeps no session records only the units it uses, as nothing invalidates by the rest.
			var reads = new compiler.semantic.DeclarationReads(context.state.declarationFacts,
				context.session == null && !context.options.checkReuse);
			var lazyRestart = semanticAssembly.lazyRestart == true && !canReuseSemantic && !context.tolerateUnresolved;
			var patchedSemantic = false, patchedHasExternChange = false;
			var keepsDeclarations = SemanticProgram.mayKeepDeclarations(previousSemantic, context.tolerateUnresolved,
				context.state.moduleSetChanges.length > 0);
			build.keepsDeclarations = keepsDeclarations;
			// Reused declarations are the same declarations, from the same modules, so what they left out is the same too.
			if (canReuseSemantic && previousSemantic != null) {
				semantic = previousSemantic.replaceBodies(canonicalProgram, selected, semanticAssembly.canonicalDelta);
				carryTolerated(context, semantic, selected);
			} else if (lazyRestart) {
				var onMiss = semanticAssembly.materializeName;
				var onAll = semanticAssembly.materializeAll;
				var fallbackSpan = semanticAssembly.entrySpan;
				if (fallbackSpan == null)
					for (name in names) {
						var state = context.state.modules.get(name);
						if (state != null) {
							fallbackSpan = state.source.span(0, 0);
							break;
						}
					}
				var lazySemantic:Null<SemanticProgram> = null;
				var missCallback:Null<(String) -> Void> = null;
				if (onMiss != null) {
					var miss:(SemanticProgram, String) -> Void = onMiss;
					missCallback = name -> {
						var s = lazySemantic;
						if (s != null)
							miss(s, name);
					};
				}
				var allCallback:Null<() -> Void> = null;
				if (onAll != null) {
					var all:(SemanticProgram) -> Void = onAll;
					allCallback = () -> {
						var s = lazySemantic;
						if (s != null)
							all(s);
					};
				}
				var madeLazy = SemanticProgram.forLazy(canonicalProgram, missCallback, allCallback,
					leftOut, context.tolerateUnresolved, fallbackSpan);
				lazySemantic = madeLazy;
				semantic = madeLazy;
				var facts = context.state.declarationFacts;
				if (facts.declarationsChangedAt >= facts.buildRevision)
					madeLazy.validateLoaded(recordedChecks(build, reads));
				for (name => group in context.state.lifetimeGroups)
					if (!semantic.lifetimeGroups.exists(name))
						semantic.lifetimeGroups.set(name, group);
			} else {
				var onlyCheckClasses:Null<Array<compiler.syntax.Ast.AstClass>> = null;
				if (previousSemantic != null && keepsDeclarations && context.session != null && !reads.unitsOnly
					&& semanticAssembly.invalidDeclarations != null) {
					var again = declarationsTypedAgain(build);
					onlyCheckClasses = [
						for (cls in canonicalProgram.classes)
							if (again.exists(cls.span.file.origin.path)) cls
					];
				}
				var patched = previousSemantic != null && keepsDeclarations
					? previousSemantic.patchClasses(canonicalProgram, leftOut, recordedChecks(build, reads),
					onlyCheckClasses) : null;
				if (patched != null) {
					semantic = patched.semantic;
					patchedSemantic = true;
					patchedHasExternChange = patched.hasExternChange;
					context.state.registerDeclarationPatch(patched.rollback, patched.commit);
					// The bodies that had an unknown name record it again.
					if (previousSemantic != null && context.tolerateUnresolved) {
						reselectTolerating(previousSemantic, semantic, canonicalProgram, selected);
						if (retentionSelected != selected)
							reselectTolerating(previousSemantic, semantic, canonicalProgram, retentionSelected);
					}
				} else {
					semantic = SemanticProgram.analyze(canonicalProgram, leftOut, context.tolerateUnresolved,
						recordedChecks(build, reads));
					// The new index records again what the declarations name that there is not; the bodies that had a name there is
					// not are typed again with the selected ones, so what they still miss is recorded, and nothing else is kept.
					if (previousSemantic != null && context.tolerateUnresolved) {
						reselectTolerating(previousSemantic, semantic, canonicalProgram, selected);
						if (retentionSelected != selected)
							reselectTolerating(previousSemantic, semantic, canonicalProgram, retentionSelected);
					}
				}
			}
			toleratedFrom = semantic;
			semantic.staticExtensions = semanticAssembly.staticExtensions;
			semantic.unitScopes = semanticAssembly.unitScopes;
			var typeUses:Map<String, compiler.types.typing.ProgramTypeUses> = [],
				nextRegistrationSummary:Null<compiler.types.typing.TypedProgramAssembler.KeptRegistrationSummary> =
					null;
			build.reads = reads;
			semantic.declarations.bindReads(reads);
			semantic.declarations.bindSourcePackages(new compiler.SourcePackages(context.options.sourcePackages));
			build.allocationAfterAnalysis = AllocationMeter.sample();
			build.analysisDoneAt = now();
			PeakProbe.mark("signature-inference-done");
			semantic.declarations.tolerateUnresolvedReadOnly = false;
			semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
			var keptTyped:Null<compiler.types.TypedDeclarations> = canReuseSemantic
				? context.state.typedDeclarations : null;
			var unkeptSources:Null<Map<String, Bool>> = null;
			var nativeOrder:Null<Array<String>> = null;
			var lazySlots:Null<compiler.types.typing.ProgramTyper.LazyDeclarationSlots> = null;
			var typedAgain:Null<Map<String, Bool>> = lazyRestart ? declarationsTypedAgain(build) : null;
			if (keptTyped == null && !context.tolerateUnresolved
				&& semanticAssembly.restoredDeclarationsValid == true && context.state.typedDeclarations != null
				&& !(context.options.checkReuse && Maps.isEmpty(semanticAssembly.invalidated))) {
				var assembled = assembleRestoredKeptDeclarations(build, false, !lazyRestart, typedAgain);
				keptTyped = assembled.declarations;
				unkeptSources = assembled.unkeptSources;
				nativeOrder = context.state.lastBuild.nativeOrder;
				if (lazyRestart)
					lazySlots = assembled.lazySlots;
			}
			// After a declaration changed, the session's typed declarations still hold for every module whose source is as it was
			// and none of whose types read, as a declaration, a fact that changed (`UnitKind.Declaration`): the others are typed again,
			// and so are the natives and each declaration's checks, which are the whole program's.
			var sessionTyped = context.state.typedDeclarations, setupAgain = false;
			if (keptTyped == null && context.session != null && keepsDeclarations && !lazyRestart
				&& semanticAssembly.invalidDeclarations != null && sessionTyped != null) {
				var again = declarationsTypedAgain(build);
				// A session restored from a store holds the generated declarations alone: the others are on their modules.
				if (context.state.storedModules.holdsRestoredDeclarations(context.state)) {
					var assembled = assembleRestoredKeptDeclarations(build, false, true, again);
					keptTyped = assembled.declarations;
					unkeptSources = assembled.unkeptSources;
				} else if (build.lowerToIr && hasStrippedStaticInitializers(sessionTyped.classes)
					&& hasUnkeptStaticInitializer(canonicalProgram, again, context.state, names)) {
					// An edited static initializer can shift `__init$partN` chunks shared with restored stripped initializers.
					keptTyped = null;
					unkeptSources = null;
				} else {
					keptTyped = sessionTyped;
					unkeptSources = again;
				}
				typedAgain = again;
				setupAgain = !(patchedSemantic && !patchedHasExternChange);
				if (!setupAgain)
					nativeOrder = context.state.lastBuild.nativeOrder;
			}
			if (keptTyped != null && build.lowerToIr && hasStrippedStaticInitializers(keptTyped.classes)
				&& (context.typesStaticInitializers || hasMissingBootIr(context.state, keptTyped.classes))) {
				// Typing every declaration again needs the whole program, and a lazy restart holds only the modules it loaded:
				// assembly keeps a build lazy only while it has the boot IR.
				if (lazyRestart)
					throw new InternalError("A lazy restart keeps static initializers whose boot IR is missing");
				keptTyped = null;
				unkeptSources = null;
			}
			// What a retry types again (`DemandBodiesNeeded`) is nothing to keep, as an edited unit is not: neither a helper nor a
			// generic owner's specialization with such a method, which would not ask again for what its methods call.
			var forced = context.forceDemandUnits;
			if (forced != null)
				for (name in forced.keys())
					semanticAssembly.invalidated.set(name, true);
			var deferred:Map<String, Map<String, Bool>> = [],
				typingSelected = context.bodyLoading.defersTyping()
					? withoutDeferrable(build, selected, deferred, previousSemantic != null) : selected;
			var settledLazy = lazyRestart && keptTyped != null && unkeptSources != null
				&& Maps.isEmpty(unkeptSources) && Maps.isEmpty(selected);
			// Both typings of a build ask for the same thing: what the second one leaves out it would take as kept from the last build.
			function typingRequest(keptTyped:Null<compiler.types.TypedDeclarations>,
					unkeptSources:Null<Map<String, Bool>>,
					lazySlots:Null<compiler.types.typing.ProgramTyper.LazyDeclarationSlots>):TypingRequest
				return {
					selected: typingSelected,
					leavesReachedBodies: !Maps.isEmpty(deferred),
					externals: context.natives.signatures(),
					entryPoint: semanticAssembly.entryPoint,
					entrySpan: semanticAssembly.entrySpan,
					requireMain: build.lowerToIr || context.requireEntry,
					emitsDescriptors: build.lowerToIr || context.lowers,
					specializations: context.state.genericSpecializations,
					syntaxResolutions: syntaxResolutions,
					nativeAbiTarget: context.nativeLayoutTarget(),
					keptTyped: keptTyped,
					unkeptSources: unkeptSources,
					setupAgain: setupAgain,
					nativeOrder: nativeOrder,
					lazySlots: lazySlots,
					facts: semanticAssembly.facts,
					retained: releasingAliases(context, retainedFromPrevious(context, names, retentionSelected,
						semanticAssembly.invalidated, semanticAssembly.owners, build.lowerToIr,
						semanticAssembly.unitsReach), retentionSelected, semanticAssembly.invalidated),
					kept: keptDeclarations(context, names, semanticAssembly, typeUses, retention.discardTypedBodies,
						summary -> nextRegistrationSummary = summary),
					reverseTypingOrder: context.options.reverseTypingOrder,
					nullSafety: context.options.nullSafety,
					lambdaTrailingValues: context.options.lambdaTrailingValues,
					everyMember: context.livePatching,
					defaults: selectedDefaults(build),
					// The editor indexes the bodies checked alone, and lint reads them.
					keepCheckedBodies: build.indexSemantics || context.readsBodies,
					keepsFailedBodies: context.keepsFailedBodies,
					unitLintFacts: context.session != null,
					repairedSyntax: repairedSyntax(build),
					previousSpecialization: previousSpecialization(context.session),
					invalidated: semanticAssembly.invalidated
				};
			// The specializations of an edited generic function wait to be made again (`SemanticAssembly`), and typing takes them: a
			// build that types twice gives them to both typings, or the second, which keeps no typed body of them, loses those no
			// unit it types asks for, while kept callers still call them.
			var specializationRegistry = context.state.genericSpecializations,
				rebuilds = specializationRegistry.takeRebuilds();
			function scheduleRebuilds():Void
				for (request in rebuilds)
					specializationRegistry.scheduleRebuild(request);
			scheduleRebuilds();
			var typedResult:compiler.types.Typer.MeasuredTypedProgram = settledLazy && keptTyped != null ? {
				program: settledTypedProgram(build, keptTyped),
				metrics: {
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
				},
				runtimeDependencies: [],
				openedStructures: [],
				enumSpecializations: [],
				typedUnits: [],
				anonymousUnits: [],
				lintUnits: [],
				ownerSpecializations: [],
				inferredSignatures: [],
				checkedBodies: []
			} : try Typer.type(semantic,
				typingRequest(keptTyped, unkeptSources, lazySlots)) catch (error:Exception) {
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
			for (name in names) {
				var state = context.state.modules.get(name), left = deferred.get(name);
				if (state != null && (left != null || state.deferredBodies != null))
					context.state.writableState(name, build.rollbackModules).deferredBodies = left;
			}
			requireKeepable(build, typedResult.failure, semantic);
			if (lazyRestart && !settledLazy && context.state.lastBuild.anonymousTypes.length > 0) {
				var existingAnon = new SymbolMap<Bool>();
				for (a in typedNew.anonymousTypes)
					existingAnon.set(SymbolTable.intern(a.name), true);
				var addedAnon = false;
				for (a in context.state.lastBuild.anonymousTypes) {
					var aSym = SymbolTable.intern(a.name);
					if (!existingAnon.exists(aSym)) {
						typedNew.anonymousTypes.push(a);
						existingAnon.set(aSym, true);
						addedAnon = true;
					}
				}
				if (addedAnon)
					typedNew.anonymousTypes.sort((left, right) -> std.Comparison.compare(left.name, right.name));
			}
			build.typedNew = typedNew;
			context.state.lastBuild.anonymousTypes = typedNew.anonymousTypes;
			var allOpenedStructures = collectAllOpenedStructures(context, names, typedNew,
				typedResult.typedUnits, semanticAssembly.invalidated, semanticAssembly.owners,
				semanticAssembly.wholeReach ?? semanticAssembly.knownReach, reads.programUnits, settledLazy,
				semanticAssembly.unitsReach?.reached);
			if (context.options.checkReuse && Maps.isEmpty(semanticAssembly.invalidated))
				verifyRestoredDeclarations(build, typedNew, allOpenedStructures);
			build.nativeTypeDescriptors = typedNew.nativeTypeDescriptors;
			context.frontendTypedFunctions = typedNew.functions.length;
			if (HostEnv.variable("HAXEON_DUMP_OPEN_STRUCTURES") != null) {
				var count = 0;
				for (u => shapes in typedResult.openedStructures) {
					var list = [for (s in shapes.keys()) if (!s.startsWith("$tinst:")) s];
					if (list.length > 0) {
						count += list.length;
						ErrorStream.write('open-structure: $u -> ${list.join(", ")}\n');
					}
				}
				var total = 0;
				for (_ in allOpenedStructures.keys())
					total++;
				ErrorStream.write('open-structure-total: $total shapes ($count unit-openings)\n');
			}
			var previousDeclarations = context.state.typedDeclarations,
				previousFacts = context.state.lastProgramFacts,
				programFacts:compiler.ir.pipeline.ProgramFacts;
			if (previousDeclarations != null && previousFacts != null
				&& previousFacts.holdsFor(previousDeclarations, typedNew, context.livePatching, allOpenedStructures)) {
				if (context.options.checkReuse) {
					var fresh = compiler.ir.pipeline.ProgramFacts.of(typedNew, context.livePatching,
						allOpenedStructures),
						diff = previousFacts.difference(fresh);
					if (diff != null)
						throw new InternalError('--check-reuse: reused ProgramFacts differs in $diff');
				}
				programFacts = previousFacts;
			} else
				programFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew, context.livePatching,
					allOpenedStructures);
			// Each shape's openness (ADR 0040) and each type's owner is a fact of its own: a change changes what read that fact alone.
			// A unit this build does not type keeps its IR, so one whose IR read a changed fact is typed again before IR
			// generation (a generic class's method body can move a type it holds to another owner), and any restored
			// class with stripped static initializers whose boot IR became stale is evicted from `keptTyped`.
			var lowering = context.state.loweringFacts, keepsSession = context.session != null;
			if (keepsSession)
				lowering.publish(context.state.queries, programFacts, context.options.checkReuse);
			build.loweringFactsChanged = keepsSession && lowering.changedAt > context.state.loweringChangesSeen;
			context.state.loweringChangesSeen = lowering.changedAt;
			var needFlippedRetype = false;
			if (build.loweringFactsChanged) {
				if (selectReleasedStaleUnits(build, typedNew))
					needFlippedRetype = true;
				if (build.lowerToIr && keptTyped != null && hasStrippedStaticInitializers(keptTyped.classes)) {
					if (lazyRestart) {
						var materializeProgram = semanticAssembly.materializeProgram;
						if (materializeProgram != null)
							canonicalProgram = materializeProgram();
						lazyRestart = false;
					}
					var rebuilt = assembleRestoredKeptDeclarations(build, true, true, typedAgain);
					keptTyped = rebuilt.declarations;
					unkeptSources = rebuilt.unkeptSources;
					lazySlots = null;
					needFlippedRetype = true;
				}
			}
			if (needFlippedRetype) {
				if (lazyRestart) {
					var materializeProgram = semanticAssembly.materializeProgram;
					if (materializeProgram != null)
						canonicalProgram = materializeProgram();
					lazyRestart = false;
					lazySlots = null;
				}
				reads = new compiler.semantic.DeclarationReads(context.state.declarationFacts,
					context.session == null && !context.options.checkReuse);
				if (canReuseSemantic && previousSemantic != null) {
					semantic = previousSemantic.replaceBodies(canonicalProgram, selected,
						semanticAssembly.canonicalDelta);
					carryTolerated(context, semantic, selected);
				} else if (patchedSemantic) {
					semantic = semantic.replaceBodies(canonicalProgram, selected);
				} else {
					semantic = SemanticProgram.analyze(canonicalProgram, leftOut, context.tolerateUnresolved,
						recordedChecks(build, reads));
					if (previousSemantic != null && context.tolerateUnresolved)
						reselectTolerating(previousSemantic, semantic, canonicalProgram, selected);
				}
				toleratedFrom = semantic;
				semantic.staticExtensions = semanticAssembly.staticExtensions;
				semantic.unitScopes = semanticAssembly.unitScopes;
				typeUses = [];
				nextRegistrationSummary = null;
				build.reads = reads;
				semantic.declarations.bindReads(reads);
				semantic.declarations.bindSourcePackages(new compiler.SourcePackages(context.options.sourcePackages));
				semantic.declarations.tolerateUnresolvedReadOnly = false;
				semantic.declarations.bindTolerated(semantic.tolerated, semantic.toleratedIn);
				scheduleRebuilds();
				typedResult = try Typer.type(semantic,
					typingRequest(keptTyped, unkeptSources, lazySlots)) catch (error:Exception) {
						semantic.declarations.bindTolerated(null, null);
						semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
						semantic.declarations.bindReads(null);
						throw error;
					};
				semantic.declarations.bindTolerated(null, null);
				semantic.declarations.tolerateUnresolvedReadOnly = (semantic.tolerated != null);
				typedNew = typedResult.program;
				requireKeepable(build, typedResult.failure, semantic);
				build.typingDoneAt = now();
				build.typedNew = typedNew;
				context.state.lastBuild.anonymousTypes = typedNew.anonymousTypes;
				build.nativeTypeDescriptors = typedNew.nativeTypeDescriptors;
				context.frontendTypedFunctions = typedNew.functions.length;
				allOpenedStructures = collectAllOpenedStructures(context, names, typedNew,
					typedResult.typedUnits, semanticAssembly.invalidated, semanticAssembly.owners,
					semanticAssembly.wholeReach ?? semanticAssembly.knownReach, reads.programUnits, false,
					semanticAssembly.unitsReach?.reached);
				programFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew, context.livePatching,
					allOpenedStructures);
				lowering.publish(context.state.queries, programFacts, context.options.checkReuse);
				context.state.loweringChangesSeen = lowering.changedAt;
			}
			build.generator = new IrGenerator(programFacts);
			if (keepsSession)
				build.generator.recordReads();
			build.typerMetrics = typedResult.metrics;
			var runtimeDependencies = typedResult.runtimeDependencies;
			build.runtimeDependencies = runtimeDependencies;
			build.openedStructures = typedResult.openedStructures;
			build.enumSpecializations = typedResult.enumSpecializations;
			build.typedUnits = typedResult.typedUnits;
			build.anonymousUnits = typedResult.anonymousUnits;
			build.lintUnits = typedResult.lintUnits;
			var session = context.session;
			if (!settledLazy && session != null) {
				if (nextRegistrationSummary != null)
					session.registrationSummary = nextRegistrationSummary;
				else if ((!canReuseSemantic && !patchedSemantic) || session.registrationSummary == null)
					session.registrationSummary = null;
				for (name => uses in typeUses)
					session.typeUses.put(context.state.queries, SymbolTable.intern(name).toInt(), uses);
			}
			if (session != null)
				for (specialization in typedResult.ownerSpecializations)
					session.ownerSpecializations.put(context.state.queries,
						IrSymbol.of(specialization.typed.name).id, specialization);
			build.inferredSignatures = typedResult.inferredSignatures;
			build.checkedBodies = typedResult.checkedBodies;
			checkTypedRuntimeDependencies(context, runtimeDependencies, names);
			context.state.semanticProgram = semantic;
			context.state.semanticProgramAt = context.state.declarationFacts.revision;
			semantic.declarations.bindReads(null);
			reportTolerated(build, toleratedFrom, names);
			var failure = build.failure;
			if (failure != null)
				recordErrors(build, failure);
		} catch (caught:CompileError) {
			// What the bodies failed with stands before anything met after them.
			var error:CompileError = build.failure ?? caught;
			reportTolerated(build, toleratedFrom, names);
			recordErrors(build, error);
			if (build.indexSemantics && (error is TypingFailure)) {
				var failure:TypingFailure = cast error;
				indexRecoveredTyping(build, failure);
				for (module in build.reindexedModules.keys())
					failure.indexedModules.set(module, true);
			}
			throw error;
		}
	}

	/**
	 * Fails with `failure`, what an editor's typing recovered from, unless the analysis can keep the program with it: it then goes on
	 * as if the program typed, with the bodies that failed on their modules (`FailedBodies`).
	 */
	static function requireKeepable(build:FrontendBuild, failure:Null<TypingFailure>, semantic:SemanticProgram):Void {
		build.failure = null;
		if (failure == null) {
			FailedBodies.record(build, []);
			return;
		}
		var bodies = FailedBodies.of(build.context.state, build.names, failure, semantic.tolerated);
		// Without tolerating, a module the parser repaired is not kept: a check reports its syntax, not what the repair types to.
		if (bodies == null || (!build.context.tolerateUnresolved && repairedSyntax(build).length > 0))
			throw failure;
		build.failure = failure;
		FailedBodies.record(build, bodies);
	}

	/** Gives each error of `error` to the module of its file. */
	static function recordErrors(build:FrontendBuild, error:CompileError):Void {
		var context = build.context, names = build.names;
		context.moduleAnalyzer.suggestImports(error.diagnostics);
		// Typing recovers from a failed body and goes on, so the error can carry one diagnostic per failed body: each goes to
		// the module of its file.
		var byPath = new SymbolMap<Array<String>>();
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var pathSym = SymbolTable.intern(state.source.path),
				list = byPath.get(pathSym);
			if (list == null) {
				list = [];
				byPath.set(pathSym, list);
			}
			list.push(name);
		}
		for (diagnostic in error.diagnostics) {
			var pathSym = SymbolTable.known(diagnostic.span.file.path),
				matching = pathSym.isNone() ? null : byPath.get(pathSym);
			if (matching == null)
				continue;
			for (name in matching) {
				var state = context.state.modules.get(name);
				// A repaired module's syntax errors are its own already (`ModuleState.syntaxRepairs`).
				if (state != null && state.diagnostics.indexOf(diagnostic) < 0)
					context.state.writableState(name, build.rollbackModules).diagnostics.push(diagnostic);
			}
		}
	}

	/** The syntax errors of the modules this build types as the parser repaired them (`ModuleState.syntaxRepairs`). */
	static function repairedSyntax(build:FrontendBuild):Array<compiler.core.Diagnostic> {
		var result:Array<compiler.core.Diagnostic> = [];
		for (name in build.names) {
			var state = build.context.state.modules.get(name);
			if (state != null)
				for (diagnostic in state.syntaxRepairs)
					result.push(diagnostic);
		}
		return result;
	}

	static function verifyRestoredDeclarations(build:FrontendBuild, typedNew:TypedProgram,
			openedStructures:Map<String, Bool>):Void {
		var context = build.context,
			names = build.names,
			semanticAssembly = build.semanticAssembly;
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
		// The program a settled restart builds in place of typing (`settledTypedProgram`): only a restart whose restored
		// declarations hold, and that restored every module's, settles. In any other build the session-wide record is the whole
		// last program, not the generated declarations a store restores, and the modules hold no restored headers to add.
		if (semanticAssembly.restoredDeclarationsValid != true || context.state.typedDeclarations == null)
			return;
		var assembled = assembleRestoredKeptDeclarations(build);
		if (!Maps.isEmpty(assembled.unkeptSources))
			return;
		var settledTyped = settledTypedProgram(build, assembled.declarations);
		function checkSet(label:String, expected:Array<String>, actual:Array<String>):Void {
			if (expected.length != actual.length) {
				var inActual = new SymbolMap<Bool>(),
					inExpected = new SymbolMap<Bool>();
				for (n in actual)
					inActual.set(SymbolTable.intern(n), true);
				for (n in expected)
					inExpected.set(SymbolTable.intern(n), true);
				var missing = [for (n in expected) {
					var sym = SymbolTable.known(n);
					if (sym.isNone() || !inActual.exists(sym)) n;
				}],
					extra = [for (n in actual) {
					var sym = SymbolTable.known(n);
					if (sym.isNone() || !inExpected.exists(sym)) n;
				}];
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
		var expectedAnon = new SymbolMap<Bool>();
		for (a in typedNew.anonymousTypes)
			expectedAnon.set(SymbolTable.intern(a.name), true);
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.structures() != null)
				for (entry in ModuleStructures.listed(state, semanticAssembly.owners,
					context.state.canonicalClassesOf(name)))
					expectedAnon.set(SymbolTable.intern(entry.name), true);
		}
		var expectedAnonNames = [for (k in expectedAnon.keys()) k.name()];
		std.Comparison.sort(expectedAnonNames);
		checkSet("anonymousTypes", expectedAnonNames, [for (a in settledTyped.anonymousTypes) a.name]);
		// A settled restart types no unit: its openings are those the restored units recorded (ADR 0040), resolved as typing's are,
		// a library function's only while the program reaches it.
		var settledOpened = collectAllOpenedStructures(context, names, settledTyped, [], [], semanticAssembly.owners,
			null, [], true,
			semanticAssembly.unitsReach?.reached),
			settledFacts = compiler.ir.pipeline.ProgramFacts.of(settledTyped, context.livePatching, settledOpened),
			freshFacts = compiler.ir.pipeline.ProgramFacts.of(typedNew, context.livePatching, openedStructures),
			factsDiff = settledFacts.difference(freshFacts);
		if (factsDiff != null)
			throw new InternalError('--check-reuse: settled ProgramFacts differs in $factsDiff');
	}

	static function appendModuleDeclarations(decls:compiler.types.TypedDeclarations.ModuleTypedDeclarations,
			classes:Array<compiler.types.TypedAst.TypedClass>, enums:Array<compiler.types.TypedAst.TypedEnum>,
			interfaces:Array<compiler.types.TypedAst.TypedInterface>,
			natives:Array<compiler.types.TypedAst.TypedNative>):Void {
		for (entry in decls.classes)
			classes.push(entry);
		for (entry in decls.enums)
			enums.push(entry);
		for (entry in decls.interfaces)
			interfaces.push(entry);
		for (entry in decls.natives)
			natives.push(entry);
	}

	/**
	 * The source paths of the modules whose declarations are typed again: those whose source is not as the last good build had it,
	 * and those a declaration of which read a fact that changed (`SemanticAssembly.invalidDeclarations`).
	 */
	public static function declarationsTypedAgain(build:FrontendBuild):Map<String, Bool> {
		var again:Map<String, Bool> = [],
			invalid = build.semanticAssembly.invalidDeclarations;
		for (name in build.names) {
			var state = build.context.state.modules.get(name);
			if (state != null
				&& (state.lastGoodRevision != state.revision || (invalid != null && invalid.exists(name))))
				again.set(state.source.path, true);
		}
		return again;
	}

	/**
	 * `selected` without the bodies an editor's analysis leaves for later (`AnalysisRequest.bodyLoading`), recorded in
	 * `deferred` by module. A first analysis leaves those of modules whose bodies are not indexed; a `warm` one, over a kept
	 * program, those of modules parsed header-only, which have no body to type. Constructors and the entry point are always typed. A body
	 * left out has its signature in the typed program, and the next full analysis selects it (`selectDeferredBodies`). A program with a `@:noGc` function defers nothing, as its audit reads every body.
	 */
	static function withoutDeferrable(build:FrontendBuild, selected:Map<String, Bool>,
			deferred:Map<String, Map<String, Bool>>, warm:Bool):Map<String, Bool> {
		var context = build.context, indexed = context.indexedBodyModules;
		if (indexed == null || BuildRetentionPolicy.mayAuditNoGc(context, build.names))
			return selected;
		var owners = build.semanticAssembly.owners,
			entryPoint = build.semanticAssembly.entryPoint,
			result:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var owner = owners.get(name);
			if (owner == null || indexed.exists(owner) || name == entryPoint || name.endsWith(".new")
				|| (warm && context.state.modules.get(owner)?.headerOnly != true))
				result.set(name, true);
			else {
				var left = deferred.get(owner);
				if (left == null)
					deferred.set(owner, left = []);
				left.set(name, true);
			}
		}
		return result;
	}

	/** Selects the bodies an earlier analysis left for later (`ModuleState.deferredBodies`) that are still declared. */
	static function selectDeferredBodies(build:FrontendBuild, selected:Map<String, Bool>):Void {
		var owners = build.semanticAssembly.owners;
		for (name in build.names) {
			var state = build.context.state.modules.get(name),
				left = state == null ? null : state.deferredBodies;
			if (left != null)
				for (body in left.keys())
					if (owners.exists(body))
						selected.set(body, true);
		}
	}

	/**
	 * How analysis checks the program's classes, enums and interfaces: each under its declaration's unit in `reads`. A
	 * declaration is not checked again when its module's source is as the last good build had it, no declaration of the module
	 * read a fact that changed (`SemanticAssembly.invalidDeclarations`), and it has a record, which its checks' reads are part
	 * of. An analysis after declarations had unresolved names (`FrontendBuild.keepsDeclarations`) checks them all, as the
	 * checks are what lists those names.
	 */
	static function recordedChecks(build:FrontendBuild,
			reads:compiler.semantic.DeclarationReads):compiler.types.DeclarationIndex.RecordedChecks {
		var context = build.context,
			facts = context.state.declarationFacts,
			invalid = build.semanticAssembly.invalidDeclarations;
		var kept:(String, String) -> Bool = (_, _) -> false;
		if (invalid != null && context.session != null && build.keepsDeclarations && !reads.unitsOnly) {
			var again = declarationsTypedAgain(build);
			kept = (name, path) -> !again.exists(path)
				&& facts.unitRecord(facts.id(compiler.semantic.DeclarationFacts.FactAspect.Unit,
				UnitKind.declaration(name))) != null;
		}
		return {reads: reads, kept: kept, verify: context.options.checkReuse};
	}

	/** Reorders restored native declarations to match the previous build's emission order, preserving any new natives at the end. */
	static function orderNatives(natives:Array<compiler.types.TypedAst.TypedNative>,
			lastBuildNativeOrder:Array<String>):Array<compiler.types.TypedAst.TypedNative> {
		if (lastBuildNativeOrder.length == 0 || natives.length == 0)
			return natives;
		var byName = new SymbolMap<compiler.types.TypedAst.TypedNative>();
		for (n in natives)
			byName.set(SymbolTable.intern(n.name), n);
		var ordered:Array<compiler.types.TypedAst.TypedNative> = [];
		for (nName in lastBuildNativeOrder) {
			var sym = SymbolTable.known(nName),
				found = sym.isNone() ? null : byName.get(sym);
			if (found != null) {
				ordered.push(found);
				byName.remove(sym);
			}
		}
		for (n in natives) {
			var sym = SymbolTable.known(n.name);
			if (!sym.isNone() && byName.exists(sym))
				ordered.push(n);
		}
		return ordered;
	}

	public static function hasStrippedStaticInitializers(classes:Array<compiler.types.TypedAst.TypedClass>):Bool {
		for (cls in classes)
			for (field in cls.fields)
				if (field.isStatic && !field.isInline && TypedAstTools.hasStrippedInitializer(field))
					return true;
		return false;
	}

	public static function hasAnyStaticInitializer(classes:Array<compiler.types.TypedAst.TypedClass>):Bool {
		for (cls in classes)
			for (field in cls.fields)
				if (field.isStatic && !field.isInline
					&& TypedAstTools.hasInitializer(field))
					return true;
		return false;
	}

	public static function countDynamicMethods(classes:Array<compiler.types.TypedAst.TypedClass>):Int {
		var count = 0;
		for (cls in classes)
			for (field in cls.fields)
				if (field.isStatic && !field.isInline && field.isDynamicMethod == true
					&& TypedAstTools.hasInitializer(field))
					count++;
		return count;
	}

	public static function hasMissingDynamicMethodCount(state:SessionState, count:Int):Bool {
		var generation = state.irGeneration;
		for (idx in 0...count)
			if (generation.kept(IrSymbol.of(IrProgramInitializers.METHOD + idx).id) == null)
				return true;
		return false;
	}

	/**
	 * Whether a boot function restored for `classes` is missing, or was made from an initializer typed again since
	 * (`FrontendIrAssemblyPhase.markStaleInitializers`), while the field it is made from was restored without its initializer.
	 */
	public static function hasMissingBootIr(state:SessionState,
			classes:Array<compiler.types.TypedAst.TypedClass>):Bool {
		var generation = state.irGeneration;
		function probeOf(cls:compiler.types.TypedAst.TypedClass, field:compiler.types.TypedAst.TypedField)
			return generation.kept(IrSymbol.of(IrProgramInitializers.PROBE + cls.name + "." + field.name).id);
		var checkedPart = false, methodIndex = 0;
		for (cls in classes)
			for (field in cls.fields)
				if (field.isStatic && !field.isInline && TypedAstTools.hasStrippedInitializer(field)) {
					if (field.isDynamicMethod == true) {
						if (generation.kept(IrSymbol.of(IrProgramInitializers.METHOD + methodIndex).id) == null)
							return true;
						methodIndex++;
						var probe = probeOf(cls, field);
						if (probe != null && IrProgramInitializers.isStaleProbe(probe))
							return true;
					} else {
						if (!checkedPart) {
							checkedPart = true;
							if (generation.kept(IrSymbol.of(IrProgramInitializers.PART + "0").id) == null)
								return true;
						}
						var probe = probeOf(cls, field);
						if (probe == null || IrProgramInitializers.isStaleProbe(probe))
							return true;
					}
				}
		return false;
	}

	static function hasUnkeptStaticInitializer(program:AstProgram, unkeptSources:Map<String, Bool>,
			sessionState:SessionState, names:Array<String>):Bool {
		for (cls in program.classes)
			if (unkeptSources.exists(cls.span.file.origin.path)) {
				for (field in cls.fields)
					if (field.isStatic && !field.isInline && field.initializer != null)
						return true;
				for (method in cls.methods)
					if (method.isStatic && method.isDynamic == true)
						return true;
			}
		// Also detect static initializers / `static dynamic` methods removed from an unkept module since the last build.
		for (name in names) {
			var state = sessionState.modules.get(name);
			if (state != null && unkeptSources.exists(state.source.path) && state.typedDeclarations != null
				&& hasAnyStaticInitializer(state.typedDeclarations.classes))
				return true;
		}
		return false;
	}

	/**
	 * The typed declarations of the modules restored as they were, from their own (`ModuleState.typedDeclarations`), and the source
	 * paths of the others; a module in `typedAgain` is among the others, its declarations being typed again.
	 */
	static function assembleRestoredKeptDeclarations(build:FrontendBuild, skipStoredStaticInits:Bool = false,
			allowStaticEviction:Bool = true, ?typedAgain:Map<String, Bool>):{
				declarations:compiler.types.TypedDeclarations,
				unkeptSources:Map<String, Bool>,
				lazySlots:compiler.types.typing.ProgramTyper.LazyDeclarationSlots
			} {
		var context = build.context,
			names = build.names,
			stored = context.state.typedDeclarations,
			classes:Array<compiler.types.TypedAst.TypedClass> = [],
			enums:Array<compiler.types.TypedAst.TypedEnum> = [],
			interfaces:Array<compiler.types.TypedAst.TypedInterface> = [],
			natives:Array<compiler.types.TypedAst.TypedNative> = [],
			unkeptSources:Map<String, Bool> = [],
			classBefore:Map<String, Int> = [],
			enumBefore:Map<String, Int> = [],
			interfaceBefore:Map<String, Int> = [];
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			var decls = (state.lastGoodRevision == state.revision
				&& (typedAgain == null || !typedAgain.exists(state.source.path))) ? state.typedDeclarations : null;
			if (decls != null && build.lowerToIr && allowStaticEviction) {
				if (skipStoredStaticInits && hasStrippedStaticInitializers(decls.classes))
					decls = null;
				else if (hasMissingBootIr(context.state, decls.classes))
					decls = null;
			}
			if (decls == null) {
				unkeptSources.set(state.source.path, true);
				classBefore.set(state.source.path, classes.length);
				enumBefore.set(state.source.path, enums.length);
				interfaceBefore.set(state.source.path, interfaces.length);
				continue;
			}
			appendModuleDeclarations(decls, classes, enums, interfaces, natives);
		}
		// If an unkept (edited) module declares or removed a non-inline static initializer or `static dynamic` method,
		// its fields can share or shift `__init$partN` / `__init$methodK` chunks with restored classes; evict stripped
		// static initializers so `bootFunction` can regenerate any affected chunk from real ASTs. A module whose declarations are
		// typed again may have removed one without its earlier declarations to tell: an edited module's went with its text.
		if (build.lowerToIr && allowStaticEviction && !skipStoredStaticInits
			&& hasStrippedStaticInitializers(classes)
			&& (typedAgain != null
			|| hasMissingDynamicMethodCount(context.state, countDynamicMethods(classes))
			|| (!Maps.isEmpty(unkeptSources)
			&& hasUnkeptStaticInitializer(build.semanticAssembly.canonicalProgram, unkeptSources, context.state,
			names)))) {
			return assembleRestoredKeptDeclarations(build, true, true, typedAgain);
		}
		natives = orderNatives(natives, context.state.lastBuild.nativeOrder);
		return {
			declarations: new compiler.types.TypedDeclarations(classes, enums, interfaces, natives,
				stored == null ? [] : stored.genericOwnerAliases),
			unkeptSources: unkeptSources,
			lazySlots: {
				classBefore: classBefore,
				enumBefore: enumBefore,
				interfaceBefore: interfaceBefore
			}
		};
	}

	static function settledTypedProgram(build:FrontendBuild, kept:compiler.types.TypedDeclarations):TypedProgram {
		var context = build.context,
			names = build.names,
			stored = context.state.typedDeclarations;
		if (stored == null)
			throw new InternalError("settled restart requires restored TypedDeclarations");
		var classes = kept.classes.concat(stored.classes),
			enums = kept.enums.concat(stored.enums);
		var anonymousByName = new SymbolMap<compiler.types.TypedAst.TypedAnonymous>();
		for (entry in context.state.lastBuild.anonymousTypes)
			anonymousByName.set(SymbolTable.intern(entry.name), entry);
		var owners = build.semanticAssembly.owners;
		for (name in names) {
			var state = context.state.modules.get(name);
			if (state != null && state.structures() != null)
				for (entry in ModuleStructures.listed(state, owners, context.state.canonicalClassesOf(name))) {
					var entrySym = SymbolTable.intern(entry.name);
					if (!anonymousByName.exists(entrySym))
						anonymousByName.set(entrySym, entry);
				}
		}
		var anonymousNames = [for (key in anonymousByName.keys()) key.name()];
		std.Comparison.sort(anonymousNames);
		var anonymousTypes:Array<compiler.types.TypedAst.TypedAnonymous> = [];
		for (key in anonymousNames) {
			var entry = anonymousByName.get(SymbolTable.intern(key));
			if (entry != null)
				anonymousTypes.push(entry);
		}
		return {
			nativeAbiTarget: context.nativeLayoutTarget(),
			genericOwnerAliases: stored.genericOwnerAliases,
			nativeTypeDescriptors: [],
			enums: enums,
			interfaces: kept.interfaces,
			classes: classes,
			functions: [],
			closurePlan: {storage: [], environments: []},
			anonymousTypes: anonymousTypes,
			natives: kept.natives,
			unboundLocals: [],
			nonExceptionThrows: [],
			lambdaTrailingValues: [],
			typedefMutations: [],
			discardedResults: [],
			unclosedDisposables: [],
			mutexDeferReleases: []
		};
	}

	/**
	 * Collects all opened structure shapes from this build's typing and unchanged units in the session, resolving any generic
	 * type-parameter openings (`$tparam:owner:param` + `$tinst:owner:param:shape`) into concrete shape names (ADR 0040). With
	 * `unitsReach`, a library function's count only while the program reaches it: the prune, which removes the others, runs later.
	 * `programReach` is what the program reaches when the edit can have stopped it reaching a library body, else null.
	 * `setUp` are the shared helpers this typing's set-up asked for (`DeclarationReads.programUnits`).
	 */
	static function collectAllOpenedStructures(context:CompilationContext, names:Array<String>,
			typedNew:compiler.types.TypedAst.TypedProgram, typedUnits:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>, programReach:Null<Map<String, Bool>>,
			setUp:Map<String, Bool>, settled:Bool = false, ?unitsReach:Map<String, Bool>):Map<String, Bool> {
		if (context.livePatching)
			return [];
		var scope = context.session;
		// What the program opens apart from the kept units `ModuleUnits.collectOpenedStructures` counts: this typing's openings,
		// and those of the shared helpers it did not ask for again.
		var typedOpened:Map<String, Bool> = [], opened = typedNew.openStructures;
		if (opened != null)
			for (entry in opened.keys())
				typedOpened.set(entry, true);
		if (!settled)
			addKeptHelperOpenings(context, names, typedNew, typedUnits, invalidated, owners, programReach, setUp,
				typedOpened);
		if (scope != null && !context.options.checkReuse && !settled && unitsReach == null) {
			var cache = scope.openedStructuresCache;
			if (cache != null && SessionState.sameDependencies(cache.moduleOrder, names)) {
				var skip:Map<String, Bool> = [];
				for (unit in typedUnits.keys())
					skip.set(unit, true);
				for (unit in invalidated.keys())
					skip.set(unit, true);
				var skipEmpty = Maps.isEmpty(skip),
					typedByName:Null<Map<String, compiler.types.TypedAst.TypedFunction>> = null,
					skipModules:Null<SymbolMap<Bool>> = null;
				if (!skipEmpty) {
					var map = new SymbolMap<Bool>();
					var facts = context.state.declarationFacts,
						unitAspect = compiler.semantic.DeclarationFacts.FactAspect.Unit;
					var allResolved = true;
					for (unit in skip.keys()) {
						var id = facts.existing(unitAspect, unit),
							rec = id >= 0 ? facts.unitRecord(id) : null;
						if (rec != null)
							map.set(SymbolTable.intern(rec.module), true);
						else {
							allResolved = false;
							break;
						}
					}
					if (allResolved)
						skipModules = map;
				}
				if (skipEmpty || skipModules != null) {
					var rawChanged = false;
					var tempRaw:Map<String, Bool> = [];
					var skippedModuleDeltas:Array<{modSym:SymbolId, oldEntries:Array<String>,
						tempEntries:Array<String>}> = [];
					for (name in names) {
						var modState = context.state.modules.get(name),
							modSym = SymbolTable.intern(name),
							ver = modState == null ? -1 : modState.units.version,
							prevVer = cache.moduleVersions.get(modSym),
							hasSkip = skipModules != null && skipModules.exists(modSym);
						if (prevVer != ver) {
							if (!rawChanged)
								scope.changeOpenedStructuresInPlace();
							var oldEntries = cache.moduleEntries.get(modSym);
							if (oldEntries != null)
								for (e in oldEntries) {
									var c = (cache.rawCounts.get(e) ?? 0) - 1;
									if (c <= 0) {
										cache.rawCounts.remove(e);
										rawChanged = true;
									} else
										cache.rawCounts.set(e, c);
								}
							var nextEntries:Array<String> = [];
							if (modState != null && modState.units.anyOpenedStructures()) {
								tempRaw.clear();
								modState.units.collectOpenedStructures([], [], [], tempRaw, false, null);
								for (e in tempRaw.keys()) {
									nextEntries.push(e);
									var prevC = cache.rawCounts.get(e) ?? 0;
									if (prevC == 0)
										rawChanged = true;
									cache.rawCounts.set(e, prevC + 1);
								}
							}
							cache.moduleVersions.set(modSym, ver);
							cache.moduleEntries.set(modSym, nextEntries);
						}
						if (hasSkip) {
							var oldEntries = cache.moduleEntries.get(modSym) ?? [];
							var tempEntries:Array<String> = [];
							if (modState != null && modState.units.anyOpenedStructures()) {
								if (typedByName == null)
									typedByName = [for (fn in typedNew.functions) fn.name => fn];
								tempRaw.clear();
								modState.units.collectOpenedStructures(typedUnits, skip, typedByName, tempRaw, false,
									null);
								for (e in tempRaw.keys())
									tempEntries.push(e);
							}
							skippedModuleDeltas.push({
								modSym: modSym,
								oldEntries: oldEntries,
								tempEntries: tempEntries
							});
						}
					}
					var nextTypedKeys:Array<String> = [for (k in typedOpened.keys()) k];
					var sameTypedKeys = nextTypedKeys.length == cache.lastTypedOpenKeys.length;
					if (sameTypedKeys && nextTypedKeys.length > 0) {
						var prevSet:Map<String, Bool> = [for (k in cache.lastTypedOpenKeys) k => true];
						for (k in nextTypedKeys)
							if (!prevSet.exists(k)) {
								sameTypedKeys = false;
								break;
							}
					}
					var deltaSame = true;
					for (d in skippedModuleDeltas) {
						if (d.oldEntries.length != d.tempEntries.length) {
							deltaSame = false;
							break;
						}
						if (d.oldEntries.length > 0) {
							var s:Map<String, Bool> = [for (e in d.oldEntries) e => true];
							for (e in d.tempEntries)
								if (!s.exists(e)) {
									deltaSame = false;
									break;
								}
							if (!deltaSame)
								break;
						}
					}
					if (!rawChanged && sameTypedKeys && deltaSame && !cache.dirtyResult)
						return cache.lastResult;
					var combinedRaw:Map<String, Bool> = [for (k in cache.rawCounts.keys()) k => true];
					if (!deltaSame) {
						for (d in skippedModuleDeltas) {
							for (e in d.oldEntries)
								if ((cache.rawCounts.get(e) ?? 0) <= 1)
									combinedRaw.remove(e);
						}
						for (d in skippedModuleDeltas)
							for (e in d.tempEntries)
								combinedRaw.set(e, true);
					}
					for (k in nextTypedKeys)
						combinedRaw.set(k, true);
					var resolved = resolveOpenedStructures(combinedRaw);
					if (deltaSame) {
						scope.changeOpenedStructuresInPlace();
						cache.lastTypedOpenKeys = nextTypedKeys;
						cache.lastResult = resolved;
						cache.dirtyResult = false;
					}
					return resolved;
				}
			}
		}
		var raw:Map<String, Bool> = [];
		for (entry in typedOpened.keys())
			raw.set(entry, true);
		var skip:Map<String, Bool> = [];
		for (unit in typedUnits.keys())
			skip.set(unit, true);
		for (unit in invalidated.keys())
			skip.set(unit, true);
		var typedByName:Map<String, compiler.types.TypedAst.TypedFunction> = [
			for (fn in typedNew.functions)
				fn.name => fn
		];
		var buildCache = scope != null && !context.options.checkReuse && !settled && unitsReach == null
			? new OpenedStructuresCache(names.copy()) : null;
		var modRaw:Null<Map<String, Bool>> = buildCache == null ? null : [];
		for (name in names) {
			var modState = context.state.modules.get(name);
			if (modState != null && modState.units.anyOpenedStructures()) {
				modState.units.collectOpenedStructures(typedUnits, skip, typedByName, raw, settled,
					modState.packageCode ? unitsReach : null);
				if (buildCache != null && modRaw != null) {
					modRaw.clear();
					modState.units.collectOpenedStructures([], [], [], modRaw, false, null);
					var entries:Array<String> = [];
					for (e in modRaw.keys()) {
						entries.push(e);
						buildCache.rawCounts.set(e, (buildCache.rawCounts.get(e) ?? 0) + 1);
					}
					var modSym = SymbolTable.intern(name);
					buildCache.moduleVersions.set(modSym, modState.units.version);
					buildCache.moduleEntries.set(modSym, entries);
				}
			} else if (buildCache != null) {
				var modSym = SymbolTable.intern(name);
				buildCache.moduleVersions.set(modSym, modState == null ? -1 : modState.units.version);
				buildCache.moduleEntries.set(modSym, []);
			}
		}
		var result = resolveOpenedStructures(raw);
		if (buildCache != null && scope != null) {
			buildCache.lastTypedOpenKeys = [for (k in typedOpened.keys()) k];
			buildCache.lastResult = result;
			buildCache.dirtyResult = !Maps.isEmpty(skip);
			scope.openedStructuresCache = buildCache;
		}
		return result;
	}

	/**
	 * Adds to `target` what the kept shared helpers open that something which stays still uses (`ModuleFunctionEdges.stillCalled`),
	 * the program's set-up (`setUp`) included: a restart that keeps the declarations records what they ask for without asking, so
	 * such a helper is neither typed nor any unit's.
	 * A shared helper is no function's, so typing asks for it again only with a function it types: one whose users are all kept is
	 * not among `typedNew`'s functions, and `ModuleUnits.collectOpenedStructures` cannot tell whether it left the program. Without
	 * its openings a warm or restarted build would close structures that a fresh build keeps open. A library function that
	 * `programReach` leaves out uses nothing: it is still held here, and the prune removes it later.
	 */
	static function addKeptHelperOpenings(context:CompilationContext, names:Array<String>,
			typedNew:compiler.types.TypedAst.TypedProgram, typedUnits:Map<String, Bool>, invalidated:Map<String, Bool>,
			owners:Map<String, String>, programReach:Null<Map<String, Bool>>, setUp:Map<String, Bool>,
			target:Map<String, Bool>):Void {
		var candidates:Array<{name:String, opened:Map<String, Bool>}> = [],
			typedNames:Null<SymbolMap<Bool>> = null;
		for (state in context.state.modules) {
			if (!state.units.anyOpenedStructures() || !state.units.anySharedHelpers())
				continue;
			for (name => unit in state.units.all) {
				var fn = unit.typed, opened = unit.openedStructures;
				if (fn == null || opened == null || !ModuleFunctionEdges.shared(fn) || typedUnits.exists(name)
					|| invalidated.exists(name))
					continue;
				var known = typedNames;
				if (known == null) {
					typedNames = known = new SymbolMap();
					for (current in typedNew.functions)
						known.set(SymbolTable.intern(current.name), true);
				}
				if (!known.exists(SymbolTable.intern(name)))
					candidates.push({name: name, opened: opened});
			}
		}
		if (candidates.length == 0)
			return;
		var typedAgain:Map<String, Bool> = [];
		for (unit in typedUnits.keys())
			typedAgain.set(unit, true);
		for (unit in invalidated.keys())
			typedAgain.set(unit, true);
		var called = ModuleFunctionEdges.stillCalled(context.state.modules, names.copy(),
			(holder, name) -> typedAgainIn(holder, typedAgain, name)
			|| (holder.packageCode && programReach != null
			&& compiler.modules.ModuleUnits.unreached(name, holder.units.typed(name), programReach)),
			owners, invalidated, context.state.declarationFacts,
			context.session == null || context.options.checkReuse ? null : context.session.unitIrFacts, setUp);
		for (candidate in candidates)
			if (called.exists(candidate.name))
				for (shape in candidate.opened.keys())
					target.set(shape, true);
	}

	static function resolveOpenedStructures(raw:Map<String, Bool>):Map<String, Bool> {
		var result:Map<String, Bool> = [],
			openedParams:Null<SymbolMap<Bool>> = null,
			paramPrefix = compiler.types.typing.ConversionResolver.TYPE_PARAM_PREFIX,
			instPrefix = compiler.types.typing.ConversionResolver.TYPE_INST_PREFIX,
			flowPrefix = compiler.types.typing.ConversionResolver.TYPE_FLOW_PREFIX;
		for (entry in raw.keys()) {
			if (entry.startsWith(paramPrefix)) {
				if (openedParams == null)
					openedParams = new SymbolMap();
				openedParams.set(SymbolTable.intern(entry.removePrefix(paramPrefix)), true);
			} else if (!entry.startsWith(instPrefix) && !entry.startsWith(flowPrefix))
				result.set(entry, true);
		}
		if (openedParams != null) {
			openForwardedParameters(raw, openedParams, flowPrefix);
			for (entry in raw.keys()) {
				if (!entry.startsWith(instPrefix))
					continue;
				var parts = entry.removePrefix(instPrefix).splitOnce("\u0001");
				if (parts == null || parts.before.isEmpty())
					continue;
				var key = parts.before,
					shape = parts.after,
					keySym = SymbolTable.known(key);
				if (!keySym.isNone() && openedParams.exists(keySym))
					result.set(shape, true);
			}
		}
		return result;
	}

	/** Opens the type parameters of callers whose values reach an open one through the flows of `raw` (ADR 0040). */
	static function openForwardedParameters(raw:Map<String, Bool>, opened:SymbolMap<Bool>, flowPrefix:String):Void {
		var callers:Map<String, Array<String>> = [],
			pending:Array<String> = [];
		for (entry in raw.keys()) {
			if (!entry.startsWith(flowPrefix))
				continue;
			var parts = entry.removePrefix(flowPrefix).splitOnce("\u0001");
			if (parts == null)
				continue;
			var flows = callers.get(parts.before);
			if (flows == null) {
				flows = [];
				callers.set(parts.before, flows);
				var symbol = SymbolTable.known(parts.before);
				if (!symbol.isNone() && opened.exists(symbol))
					pending.push(parts.before);
			}
			flows.push(parts.after);
		}
		var next = 0;
		while (next < pending.length) {
			var flows = callers.get(pending[next++]);
			if (flows == null)
				continue;
			for (caller in flows) {
				var symbol = SymbolTable.intern(caller);
				if (!opened.exists(symbol)) {
					opened.set(symbol, true);
					pending.push(caller);
				}
			}
		}
	}

	/**
	 * Selects every unit of `program` kept from an earlier build whose IR read a lowering fact that changed since
	 * (`LoweringFacts.staleIr`), so it is typed and lowered again: its body may be released, and the IR of a unit typing does
	 * not visit is the one it kept. A generated function is typed with what it is made for; a shared helper is no function's (its
	 * origin is its subject), so it is invalidated and the functions of `program` using it, directly or through other shared
	 * helpers, are typed again and ask for it again. A stale unit `program` no longer has is invalidated and not typed: what typing
	 * it met and asked for (its structures, the helpers it calls) is no part of the program, and the prune drops it. Returns
	 * whether any unit was selected.
	 */
	static function selectReleasedStaleUnits(build:FrontendBuild, program:TypedProgram):Bool {
		var context = build.context,
			names = build.names,
			assembly = build.semanticAssembly,
			selected = assembly.selected,
			invalidated = assembly.invalidated,
			added = false,
			queries = context.state.queries,
			generation = context.state.irGeneration,
			lowering = context.state.loweringFacts,
			staleHelpers = new SymbolMap<Bool>(),
			reached:Null<SymbolMap<Bool>> = null,
			typedReach:Null<Map<String, Bool>> = null;
		final invalidatedBefore = invalidated.copy();
		function sourceUnit(fn:TypedFunction):String
			return fn.origin == null ? fn.name : LambdaName.outermost(fn.origin);
		function inProgram(holder:ModuleState, unitName:String, fn:TypedFunction):Bool {
			var map = reached;
			if (map == null) {
				map = new SymbolMap();
				for (current in program.functions)
					map.set(SymbolTable.intern(current.name), true);
				reached = map;
			}
			var unitSym = SymbolTable.known(unitName);
			if (!unitSym.isNone() && map.exists(unitSym))
				return true;
			// Incremental typing omits unchanged declarations. Their cached bodies still participate
			// unless the declaration went away or the demand walk dropped a package body.
			if (ModuleFunctionEdges.shared(fn)
				|| fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization)
				return false;
			// A closure is regenerated with its outermost declaration. If that declaration
			// was just typed, an absent closure was removed by the edit.
			var source = sourceUnit(fn), sourceSym = SymbolTable.known(source);
			if ((!sourceSym.isNone() && map.exists(sourceSym)) || assembly.owners.get(source) != holder.name)
				return false;
			var wholeReach = assembly.wholeReach;
			if (!holder.packageCode || wholeReach == null)
				return true;
			if (wholeReach.exists(source))
				return true;
			// The demand walk reads what a body's text names; only typing told of the others a body uses (an operation's helper),
			// which an unchanged body does not have typed again.
			var typed = typedReach;
			if (typed == null) {
				var walk = new ProgramUnits.RestoredReach(context.state, assembly.owners,
					assembly.canonicalProgram.classes, invalidatedBefore, wholeReach);
				for (current in program.functions)
					walk.followTyped(current);
				typed = walk.reached;
				typedReach = typed;
			}
			return typed.exists(source);
		}
		function select(unitName:String, fn:TypedFunction):Void {
			if (ModuleFunctionEdges.shared(fn)) {
				staleHelpers.set(SymbolTable.intern(unitName), true);
				invalidated.set(unitName, true);
			} else {
				var target = sourceUnit(fn);
				selected.set(target, true);
				invalidated.set(target, true);
				// A specialization's method, whose source is the generic declaration's method, is typed again with its owner: the
				// owner is kept whole (`retainedOwners`), or keeps a method (`ProgramTyper.canReuseOwnerMethod`), unless the method
				// is invalidated by its own name.
				if (fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization)
					invalidated.set(unitName, true);
			}
			added = true;
		}
		for (name in names) {
			var modState = context.state.modules.get(name);
			if (modState == null)
				continue;
			for (unitName => unit in modState.units.all) {
				var fn = unit.typed, ir = unit.ir;
				if (fn == null || ir == null || unit.irPending || selected.exists(unitName))
					continue;
				if (!lowering.staleIr(queries, generation, ir.symbol.id, ir))
					continue;
				if (inProgram(modState, unitName, fn))
					select(unitName, fn);
				else {
					invalidated.set(unitName, true);
					// A shared helper this build's typing did not ask for is the program's while a kept unit uses it: that unit
					// is typed again below and asks for it again, and without one the helper leaves.
					if (ModuleFunctionEdges.shared(fn))
						staleHelpers.set(SymbolTable.intern(unitName), true);
				}
			}
		}
		var facts = context.state.declarationFacts,
			irFacts = context.session == null ? null : context.session.unitIrFacts,
			users = new SymbolMap<Bool>(),
			growing = !staleHelpers.isEmpty();
		while (growing) {
			growing = false;
			for (name in names) {
				var modState = context.state.modules.get(name);
				if (modState != null)
					for (unitName => unit in modState.units.all) {
						var fn = unit.typed;
						if (fn == null)
							continue;
						var unitSym = SymbolTable.intern(unitName);
						if (users.exists(unitSym) || staleHelpers.exists(unitSym)
							|| !inProgram(modState, unitName, fn))
							continue;
						var edge = ModuleFunctionEdges.helperEdge(modState, unitName, facts, irFacts),
							uses = edge == null ? null : edge.uses;
						if (uses != null && uses.any(helper -> {
							var helperSym = SymbolTable.known(helper);
							!helperSym.isNone() && staleHelpers.exists(helperSym);
						})) {
							users.set(unitSym, true);
							select(unitName, fn);
							growing = growing || staleHelpers.exists(unitSym);
						}
					}
			}
		}
		return added;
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
			var state = context.state.modules.get(name);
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
		var byPath = new SymbolMap<compiler.core.Source.SourceFile>();
		for (state in context.state.modules)
			byPath.set(SymbolTable.intern(state.source.path), state.source);
		var selectedOwners = new SymbolMap<Bool>();
		for (name in selected.keys()) {
			var dot = name.find(".");
			while (dot != null) {
				selectedOwners.set(SymbolTable.intern(name.slice(name.startIndex(), dot)), true);
				dot = name.find(".", name.indexAfter(dot));
			}
		}
		var lineCache:Array<SourceLineIndex> = [],
			index = tolerated.length;
		while (index-- > 0) {
			var fn = functions[index],
				diagnostic = tolerated[index],
				pathSym = SymbolTable.known(diagnostic.span.file.path),
				current = pathSym.isNone() ? null : byPath.get(pathSym),
				drop = current == null;
			if (!drop && fn != null) {
				if (selected.exists(fn))
					drop = true;
				else {
					var initOwner = UnitKind.initializedClass(fn);
					if (initOwner != null) {
						var classDecl = semantic.declarations.classes.header(initOwner),
							ownerSym = SymbolTable.known(initOwner);
						if (classDecl == null || (!ownerSym.isNone() && selectedOwners.exists(ownerSym))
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
		var moduleFunctions:Null<SymbolMap<Bool>> = null;
		for (fn in functions)
			if (fn != null && !selected.exists(fn)) {
				var initOwner = UnitKind.initializedClass(fn);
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
				if (moduleFunctions == null) {
					var fnMap = new SymbolMap<Bool>();
					for (declared in program.functions)
						fnMap.set(SymbolTable.intern(declared.name), true);
					moduleFunctions = fnMap;
				}
				// A function renamed or removed since has nothing to type again.
				var fnSym = SymbolTable.known(fn);
				if (!fnSym.isNone() && moduleFunctions.exists(fnSym))
					selected.set(fn, true);
			}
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

	static function matchingMultiLines(bytes:std.bytes.Bytes, candidates:Null<Array<Int>>, line:std.bytes.Bytes,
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

	static function sameBytes(left:std.bytes.Bytes, leftStart:Int, right:std.bytes.Bytes, rightStart:Int,
			length:Int):Bool {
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
	 * After a typing that recovered from failed bodies, the selected modules get new semantic models with what typing found indexed,
	 * as a successful build would index it: the bodies that typed, the bodies that failed as far as they type
	 * (`TypingFailure.partial`), and the bodies an earlier build typed that this one kept. An editor then has the types the typer
	 * found everywhere, also around an error and in what the parser repaired. The build still fails; the models are only what the
	 * editor reads.
	 */
	static function indexRecoveredTyping(build:FrontendBuild, failure:TypingFailure):Void {
		rebuildSemanticIndex(build, failure.inferredFieldTypes);
		var context = build.context,
			owners = build.semanticAssembly.owners,
			selected = build.semanticAssembly.selected,
			found = failure.typed.concat(failure.partial),
			typedByName = [for (fn in found) fn.name => fn];
		for (fn in found) {
			var module = recoveredFunctionModule(build, fn, owners, typedByName, 0);
			if (module != null && build.reindexedModules.exists(module))
				indexRecoveredFunction(build, module, fn);
		}
		// What this build did not type is as the last build that typed it left it: not a body it selected, which it typed again,
		// whatever became of it, nor a lambda of one.
		for (module in build.reindexedModules.keys()) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn != null && fn.releasedReaches == null && !typedByName.exists(name)
						&& !selectedOrigin(fn, selected, state.units, 0)
						&& !FrontendLoweringPhase.defaultCopy(build, fn))
						indexRecoveredFunction(build, module, fn);
				}
		}
		indexCheckedBodies(build, failure.checkedBodies);
		// The unannotated declarations that typed keep the types the table gave them, beside the error.
		for (key => signature in failure.inferredSignatures) {
			var module = owners.get(key);
			if (module != null && build.reindexedModules.exists(module))
				recordInferredSignature(context, module, key, signature);
		}
		var models = modelsByClass(context, build.reindexedModules);
		for (key => type in failure.inferredFieldTypes) {
			var parentSym = SymbolTable.known(QualifiedName.parentOrEmpty(key)),
				owning = parentSym.isNone() ? null : models.get(parentSym);
			if (owning != null)
				for (model in owning)
					model.index.recordInferredField(key, type);
		}
	}

	/**
	 * Indexes, in the modules whose models this build made anew, the bodies it kept as they were: it types a body again in a module
	 * that did not change (`FailedBodies.select`, `reselectTolerating`), whose others are not of its typed program.
	 */
	public static function indexKeptBodies(build:FrontendBuild):Void {
		var context = build.context, indexedBodies = context.indexedBodyModules;
		for (module in build.reindexedModules.keys()) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name => unit in state.units.all) {
					var fn = unit.typed;
					if (fn == null || fn.releasedReaches != null || build.typedByName.exists(name)
						|| FrontendLoweringPhase.defaultCopy(build, fn))
						continue;
					indexRecoveredFunction(build, module, fn);
					if (context.session != null && indexedBodies != null && !indexedBodies.exists(module))
						context.session.moduleRecord(state).markUnindexedBody(name);
				}
		}
	}

	/** Indexes `fn`, a function of `module` a failed typing left, as `FrontendLoweringPhase.publishFunctions` indexes one. */
	static function indexRecoveredFunction(build:FrontendBuild, module:String,
			fn:compiler.types.TypedAst.TypedFunction):Void {
		var context = build.context,
			state = context.state.modules.get(module),
			model = state == null ? null : state.semanticModel,
			indexedBodies = context.indexedBodyModules;
		if (model == null)
			return;
		if (indexedBodies == null || indexedBodies.exists(module))
			model.index.indexTypedFunction(fn, context.state.semanticWorkspace.resolveSymbolId,
				context.state.semanticWorkspace.resolveEnumCaseId, build.token);
		else
			model.index.indexTypedSignature(fn, context.state.semanticWorkspace.resolveSymbolId);
	}

	/** Whether `fn` is a body of `selected`, or a lambda written in one, through the functions of `units`. */
	public static function selectedOrigin(fn:compiler.types.TypedAst.TypedFunction, selected:Map<String, Bool>,
			units:compiler.modules.ModuleUnits, depth:Int):Bool {
		if (selected.exists(fn.name))
			return true;
		var origin = fn.origin;
		if (origin == null || depth > 64)
			return false;
		if (selected.exists(origin))
			return true;
		var parent = units.typed(origin);
		return parent != null && selectedOrigin(parent, selected, units, depth + 1);
	}

	static function recordInferredSignature(context:CompilationContext, module:String, key:String,
			signature:compiler.types.DeclarationTypes.InferredSignature):Void {
		var state = context.state.modules.get(module),
			model = state == null ? null : state.semanticModel;
		if (model != null)
			model.index.recordInferredSignature(key, signature);
	}

	/** The module of a function a failed typing made, as `resolveFunctionModule` finds it, or null when its origin is not known. */
	static function recoveredFunctionModule(build:FrontendBuild, fn:compiler.types.TypedAst.TypedFunction,
			owners:Map<String, String>, typedByName:Map<String, compiler.types.TypedAst.TypedFunction>,
			depth:Int):Null<String> {
		if (owners.exists(fn.name))
			return owners.get(fn.name);
		var origin = fn.origin;
		if (origin == null || depth > 64)
			return null;
		if (owners.exists(origin))
			return owners.get(origin);
		var subject = build.subjectModule(origin);
		if (subject != null)
			return subject;
		var held = UnitKind.module(origin, owners);
		if (held != null)
			return held;
		var parent = typedByName.get(origin);
		return parent == null ? null : recoveredFunctionModule(build, parent, owners, typedByName, depth + 1);
	}

	/** The types typing gave the unannotated fields of the typed program, by key. */
	public static function typedFieldTypes(build:FrontendBuild):Map<String, CompilerType> {
		var inferred = build.semanticAssembly.inferredDeclarations, result:Map<String, CompilerType> = [];
		for (classDecl in build.typed().classes)
			for (field in classDecl.fields)
				if (inferred.exists(classDecl.name + "." + field.name))
					result.set(classDecl.name + "." + field.name, field.type);
		return result;
	}

	public static function resetSemanticModel(state:ModuleState, ast:AstProgram,
			?tokens:compiler.syntax.TokenTable):Void {
		var previous = state.semanticModel;
		state.semanticModel = new compiler.semantic.SemanticModel(ast, state.source, state.name,
			state.revision, tokens ?? state.keptTokens(),
			previous == null ? null : previous.declarationsFor(ast, state.revision));
		state.clearUnindexedBodies();
	}

	public static function moduleDeclarationKeys(state:SessionState, id:Int,
			canonical:compiler.semantic.CanonicalModule):compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys {
		var kind = state.declarationKeys, kept = kind.kept(id);
		if (kept == null
			|| !kept.madeFrom(canonical.classes, canonical.abstracts, canonical.enums,
			canonical.interfaces, canonical.programFunctions))
			kept = new compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys(canonical.classes,
				canonical.abstracts, canonical.enums, canonical.interfaces,
				canonical.programFunctions);

		return kind.put(state.queries, id, kept);
	}

	/** A body-only edit registers only transient functions. A patch already replaced its module's keys. */
	public static function editDeclarationKeys(snapshot:SessionState, programNames:compiler.semantic.ProgramNames,
			semantic:SemanticProgram):compiler.types.typing.DeclarationKeys {
		var cachedKeys = semantic.fastDeclarationKeys;
		if (cachedKeys == null) {
			var moduleKeys:Array<compiler.types.typing.DeclarationKeys.ModuleDeclarationKeys> = [];
			for (name in programNames.moduleOrder) {
				var keys = snapshot.declarationKeys.kept(snapshot.inputs.moduleId(name));
				if (keys != null)
					moduleKeys.push(keys);
			}
			cachedKeys = new compiler.types.typing.DeclarationKeys(semantic, moduleKeys);
			semantic.fastDeclarationKeys = cachedKeys;
		} else
			cachedKeys.clearTransient();

		return cachedKeys;
	}

	public static function seedEditTypes(snapshot:SessionState, programNames:compiler.semantic.ProgramNames,
			semantic:SemanticProgram,
			typedDeclarations:compiler.types.TypedDeclarations,
			declTypes:compiler.types.typing.DeclarationTypeTable):Void {
		var cachedInferred = semantic.fastInferredSignatures;
		var inferredByKey:Map<String, compiler.types.DeclarationTypes.InferredSignature>;
		if (cachedInferred == null) {
			inferredByKey = [];
			for (modState in snapshot.modules) {
				var record = modState.sessionRecord;
				if (record != null)
					for (key => sig in record.inferredSignatures)
						inferredByKey.set(key, sig);
			}
			semantic.fastInferredSignatures = inferredByKey;
		} else
			inferredByKey = cachedInferred;
		if (!Maps.isEmpty(inferredByKey))
			declTypes.seedFunctions(key -> inferredByKey.get(key), [], false);
		var cachedFields = semantic.fastInferredFields;
		var inferredFields:Map<String, compiler.types.Type.CompilerType>;
		if (cachedFields == null) {
			inferredFields = [];
			for (cls in typedDeclarations.classes)
				for (field in cls.fields) {
					var key = cls.name + "." + field.name;
					if (programNames.inferredDeclarations.exists(key))
						inferredFields.set(key, field.type);
				}
			semantic.fastInferredFields = inferredFields;
		} else
			inferredFields = cachedFields;
		for (key => fieldType in inferredFields)
			declTypes.seedField(key, fieldType);
	}

	/**
	 * New semantic models for the modules whose functions were selected, and for those whose model shows an unannotated field with
	 * another type than `fieldTypes` (the types typing gave, by key), with their type references indexed.
	 */
	public static function rebuildSemanticIndex(build:FrontendBuild, fieldTypes:Null<Map<String, CompilerType>>):Void {
		if (!build.indexSemantics) {
			build.reindexedModules = [];
			build.allocationAfterIndexRebuild = AllocationMeter.sample();
			return;
		}
		var context = build.context;
		var reindexedModules = indexedModules(build);
		if (build.indexSemantics && fieldTypes != null) {
			var classModules = new SymbolMap<String>();
			for (name in build.names) {
				var state = context.state.modules.get(name), ast = state == null ? null : state.ast;
				if (ast != null)
					for (classDecl in ast.classes)
						classModules.set(SymbolTable.intern(ModuleCanonicalizer.typePath(name, ast.packageName,
							classDecl.name, classDecl.visibility)), name);
			}
			for (key => type in fieldTypes) {
				var parentSym = SymbolTable.known(QualifiedName.parentOrEmpty(key)),
					module = parentSym.isNone() ? null : classModules.get(parentSym);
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
				// A check may have parsed this module without retaining tokens. Re-lex the same
				// conditional source, never the unprocessed directives or inactive branches.
				var tokens = state.keptTokens();
				if (tokens == null)
					tokens = new compiler.syntax.Lexer(state.source,
						compiler.syntax.ConditionalCompilation.process(state.source,
						context.rawDefines()).text).tokenizeTable();
				resetSemanticModel(state, state.parsedAst(), tokens);
			}
			context.state.semanticWorkspace.invalidateResolutionCache();
			if (context.options.checkReuse)
				context.state.semanticWorkspace.checkResolutionIndexes();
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
		if (build.indexSemantics) {
			for (module in assembly.staleModules.keys()) {
				var state = build.context.state.modules.get(module);
				if (state != null && !state.packageCode)
					modules.set(module, true);
			}
			// Modules restored from a disk build cache have no SemanticModel yet: build their declaration/type index
			// without re-typing their bodies so cross-module hover, completion and go-to-definition resolve them.
			for (name in build.names) {
				var state = build.context.state.modules.get(name);
				if (state != null && state.semanticModel == null)
					modules.set(name, true);
			}
		}
		return modules;
	}

	/**
	 * When an indexing analysis (such as `LanguageService`), or one whose caller reads the bodies itself
	 * (`AnalysisRequest.readsBodies`), warm-boots from a disk build cache, restored units carry released
	 * headers (`TypedFunction.releasedReaches != null`) without body expressions. Select those units for modules whose bodies
	 * must be indexed now so their locals and expressions are typed and indexed, while leaving untouched dependency and stdlib
	 * modules restored without re-typing. A caller that reads the bodies itself also gets those the module holds no typed function
	 * of: the store kept them, or no build reached them.
	 */
	static function selectReleasedIndexedBodies(build:FrontendBuild, selected:Map<String, Bool>):Void {
		var context = build.context,
			indexedBodies = context.indexedBodyModules,
			owners = build.semanticAssembly.owners;
		for (name in build.names) {
			var state = context.state.modules.get(name);
			if (state == null)
				continue;
			if (indexedBodies != null) {
				if (!indexedBodies.exists(name))
					continue;
			} else if (state.source.isStandardLibrarySource || state.packageCode)
				continue;
			for (unitName => unit in state.units.all) {
				var typed = unit.typed;
				// A lambda is indexed with its enclosing body. Selecting it separately would mark it as
				// independently typed when publishing an otherwise unchanged restored module.
				if ((typed != null ? typed.releasedReaches != null : context.readsBodies)
					&& !LambdaName.is(unitName)
					&& owners.exists(unitName)
					&& !selected.exists(unitName))
					selected.set(unitName, true);
			}
		}
	}

	/**
	 * The interface defaults this build selects (`SemanticAssemblyResult.defaultUnits`), from its own declarations of them: a program
	 * kept from the last build (`SemanticProgram.replaceBodies`) keeps the bodies its interfaces had.
	 */
	static function selectedDefaults(build:FrontendBuild):Array<compiler.types.typing.ProgramTyper.SelectedDefault> {
		var assembly = build.semanticAssembly;
		if (Maps.isEmpty(assembly.defaultUnits))
			return [];
		var result:Array<compiler.types.typing.ProgramTyper.SelectedDefault> = [];
		for (declaration in assembly.canonicalProgram.interfaces)
			for (method in declaration.methods)
				if (method.isDefault == true && assembly.selected.exists(declaration.name + "." + method.name))
					result.push({contract: declaration, method: method});
		return result;
	}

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

	/**
	 * What the typer takes of the build's declarations from the session: the declaration keys of each module, put in the session's
	 * database, the kept ones for a module that keeps its canonical declarations (`SessionState.declarationKeys`); and the signatures
	 * of the unannotated functions earlier builds typed (`ModuleSessionRecord.inferredSignatures`), read from the module that owns each, which
	 * the typer gives the functions it does not type again.
	 */
	static function keptDeclarations(context:CompilationContext, names:Array<String>,
			assembly:compiler.semantic.SemanticAssembly.SemanticAssemblyResult,
			typeUses:Map<String, compiler.types.typing.ProgramTypeUses>, discardTypedBodies:Bool,
			?keepRegistrationSummary:(compiler.types
		.typing.TypedProgramAssembler.KeptRegistrationSummary) -> Void):compiler.types
		.typing.ProgramTyper.KeptDeclarations {
		var state = context.state, moduleKeys = [];
		for (name in names) {
			var module = state.modules.get(name);
			if (module == null)
				continue;
			var id = state.inputs.moduleId(name);
			var canonical = state.canonicalModules.kept(id) ?? compiler.semantic.CanonicalModule.EMPTY;
			moduleKeys.push(moduleDeclarationKeys(state, id, canonical));
		}
		var modules = state.modules, owners = assembly.owners, unitsReach = assembly.unitsReach;
		function signature(key:String):Null<compiler.types.DeclarationTypes.InferredSignature> {
			var owner = owners.get(key), module = owner == null ? null : modules.get(owner);
			return module == null ? null : module.inferredSignature(key);
		}
		var session = context.session,
			keepsSession = session != null,
			parallelCache = session == null ? null : session.parallelSafety,
			keptSummary = session == null || context.options.checkReuse ? null : session.registrationSummary;
		var typeUsesLookup:Null<(String) -> Null<compiler.types.typing.ProgramTypeUses>> = null;
		if (session != null) {
			var typeUsesKind = session.typeUses;
			typeUsesLookup = name -> typeUsesKind.kept(SymbolTable.intern(name).toInt());
		}
		var lastUnits = session == null ? null : session.programUnits;
		var hasRestoredFunctions = false;
		if (lastUnits == null)
			for (name in names) {
				var module = modules.get(name);
				if (module != null) {
					for (_ => unit in module.units.all)
						if (unit.typed != null) {
							hasRestoredFunctions = true;
							break;
						}
					if (hasRestoredFunctions)
						break;
				}
			}
		var forEachKeptFunction:Null<(compiler.types.TypedAst.TypedFunction -> Void) -> Void> = !hasRestoredFunctions
			? null : visit -> {
				for (name in names) {
					var module = modules.get(name);
					if (module != null)
						for (_ => unit in module.units.all) {
							var fn = unit.typed;
							if (fn != null)
								visit(fn);
						}
				}
			};
		function checkedBody(name:String):Bool {
			var owner = owners.get(name), module = owner == null ? null : modules.get(owner);
			return module != null && module.lastGoodRevision == module.revision && !assembly.invalidated.exists(name)
				&& module.units.typedBody(name);
		}
		return {moduleKeys: moduleKeys,
			discardTypedBodies: discardTypedBodies,
			signature: signature,
			check: context.options.checkReuse,
			memberDemands: lastUnits == null ? null : lastUnits.unitNotes,
			memberNoteSummary: lastUnits == null ? null : lastUnits.memberNoteSummary(),
			forEachKeptFunction: forEachKeptFunction,
			typeUses: typeUsesLookup,
			keepTypeUses: keepsSession ? (name, uses) -> typeUses.set(name, uses) : null,
			checkedBody: context.restoredHeaders == null || context.lowers ? null : checkedBody,
			keptFunction: name -> {
				var owner = owners.get(name), module = owner == null ? null : modules.get(owner);
				// One that is stale and not selected is none to keep: the typer types it when code it types reaches it.
				module == null || (assembly.invalidated.exists(name) && !assembly.selected.exists(name)) ? null
					: module.units.typed(name);
			},
				followRestored: unitsReach == null ? null : unitsReach.follow,
				declares: name -> owners.exists(name),
				parallelCache: parallelCache,
				registrationSummary: keptSummary,
				keepRegistrationSummary: keepsSession && !context.options.checkReuse ? keepRegistrationSummary : null};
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

	public static function publishIndex(build:FrontendBuild):Void {
		if (build.indexSemantics) {
			indexTypedInitializers(build.context, build.typed(), build.reindexedModules);
			indexCheckedBodies(build, build.checkedBodies);
			// An unannotated function's signature, as the table gave it, also where this build did not index its body.
			for (module in build.reindexedModules.keys()) {
				var state = build.context.state.modules.get(module);
				if (state != null) {
					var model = state.semanticModel;
					if (model != null)
						for (unit in state.units.all)
							if (unit.typed != null && unit.typed.releasedReaches != null)
								model.index.indexTypedSignature(unit.typed,
									build.context.state.semanticWorkspace.resolveSymbolId);
					var record = state.sessionRecord;
					if (record != null)
						for (key => signature in record.inferredSignatures)
							recordInferredSignature(build.context, module, key, signature);
				}
			}
			// A compile that keeps no session keeps no signatures in its modules: this build's are all they have.
			if (build.context.session == null) {
				var owners = build.semanticAssembly.owners;
				for (key => signature in build.inferredSignatures) {
					var module = owners.get(key);
					if (module != null && build.reindexedModules.exists(module))
						recordInferredSignature(build.context, module, key, signature);
				}
			}
		}
		build.allocationAfterIndexPublication = AllocationMeter.sample();
	}

	/**
	 * What unchanged cached functions, and the generated functions they call, still take from the previous typed program:
	 * generic owners and the other generated classes (no source declares them) they refer to, and the static fields they read.
	 * A function of a module the program no longer has counts as one typed again (`withFunctionsLeaving`). With `unitsReach`, a
	 * function counts once the program reaches it: what the units' others name is another program's.
	 */
	static function retainedFromPrevious(context:CompilationContext, modules:Array<String>, given:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>, lowerToIr:Bool,
			unitsReach:Null<ProgramUnits.RestoredReach>):Null<RetainedFromPrevious> {
		var previous = context.state.typedDeclarations;
		if (previous == null)
			return null;
		var selected = withFunctionsLeaving(context.state, context.session, modules, given);
		var facts = context.state.declarationFacts;
		var session = context.session, demand = new RetentionDemand(facts);
		var cached = lowerToIr && session != null && unitsReach == null
			? retainedFromPreviousCached(context, session, previous, modules, selected, invalidated, owners, facts,
			demand)
			: null;
		if (cached != null && !context.options.checkReuse)
			return cached;
		// In check mode build the independent roots and member lists from the current modules.
		// As pruning keeps them (`pruneModule`): not typed again, and neither the helper nor its origin invalidated.
		var helpers:Map<String, compiler.types.TypedAst.TypedFunction> = [];
		for (module in modules) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name in ModuleFunctionEdges.madeHelpers(state).keys()) {
					var fn = state.units.typed(name);
					if (fn != null && !selected.exists(name) && !invalidated.exists(name)
						&& (fn.origin == null || !invalidated.exists(fn.origin))) {
						if (standaloneHelper(facts, name, fn))
							helpers.set(name, fn);
					}
				}
		}
		var specializations = retainedOwners(session, previous.classes, invalidated, facts);
		if (cached != null)
			checkRetained("owner", cached.specializations, specializations);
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
		if (Maps.isEmpty(known) && Maps.isEmpty(knownEnums)) {
			if (cached != null) {
				checkRetained("helper", cached.helpers, helpers);
				demand.check(known, knownEnums, new RetentionScan());
				return cached;
			}
			return {
				declarations: previous,
				classes: demand.classes,
				enums: demand.enums,
				helpers: helpers,
				specializations: specializations
			};
		}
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
		var scan = new RetentionScan(), enumsByHash = new SymbolMap<String>();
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
				enumsByHash.set(SymbolTable.intern(hash), name);
		}
		var anySelected = !Maps.isEmpty(selected),
			irFacts = context.options.checkReuse || session == null ? null : session.unitIrFacts,
			calledAgain = helpersMadeAgain(context.state, modules, selected, invalidated, owners, irFacts);
		dropUnretainedNonStandaloneHelpers(facts, helpers, calledAgain);
		if (cached != null)
			checkRetained("helper", cached.helpers, helpers);
		for (module in modules) {
			var state = context.state.modules.get(module);
			if (state != null)
				for (name => entry in ModuleFunctionEdges.retention(state, irFacts, previous.genericOwnerAliases)) {
					if (anySelected && typedAgainIn(state, selected, name))
						continue;
					var hashSym = entry.enumHash == null ? SymbolId.NONE : SymbolTable.known(entry.enumHash),
						helperOf = hashSym.isNone() ? null : enumsByHash.get(hashSym);
					if (entry.owner != null)
						addMember(scan.byOwner, entry.owner, entry);
					else if (helperOf != null)
						addMember(scan.byEnum, helperOf, entry);
					else if (entry.specialization != null)
						addMember(scan.bySpecialization, entry.specialization, entry);
					else if (entry.mentions != null) {
						var nameSym = SymbolTable.known(name);
						if (nameSym.isNone() || calledAgain.get(nameSym) != false)
							scan.roots.push(entry);
					}
				}
		}
		// The kept units ask for the specializations their records name: a unit typed again asks while it is typed, a
		// specialization or a specialized owner's member only once it is reached, and a function its module no longer declares
		// not at all.
		var inBuild = new SymbolMap<Bool>(), asked:Map<String, Array<Int>> = [];
		for (module in modules)
			inBuild.set(SymbolTable.intern(module), true);
		for (id in 0...facts.resultLimit) {
			var record = facts.unitRecord(id);
			if (record == null || !record.hasSpecializations)
				continue;
			var modSym = SymbolTable.known(record.module);
			if (modSym.isNone() || !inBuild.exists(modSym))
				continue;
			var unit = facts.name(id),
				holder = context.state.modules.get(record.module),
				fn = holder == null ? null : holder.units.typed(unit);
			if (selected.exists(unit) || invalidated.exists(unit) || !isDemandRoot(unit, fn, owners))
				continue;
			var specCount = record.specializationCount;
			var list:Array<Int> = [];
			list.resize(specCount);
			for (s in 0...specCount) {
				var fact = record.specializationAt(s);
				list[s] = fact;
				scan.requests.push(fact);
			}
			asked.set(unit, list);
		}
		if (unitsReach != null) {
			final from:ProgramUnits.RestoredReach = unitsReach,
				demanded = new RetentionDemand.ReachedDemand(from, demand, scan, asked);
			demanded.take(known, knownEnums);
			return {
				declarations: previous,
				classes: demand.classes.copy(),
				enums: demand.enums.copy(),
				takenSince: () -> demanded.take(known, knownEnums),
				helpers: helpers,
				specializations: specializations
			};
		}
		if (cached == null) {
			for (entry in scan.roots)
				demand.entries.push(entry);
			for (id in scan.requests)
				demand.request(id);
			demand.drain(known, knownEnums, scan.members);
		}
		if (context.options.checkReuse)
			demand.check(known, knownEnums, scan);
		if (cached != null)
			return cached;
		return {
			declarations: previous,
			classes: demand.classes,
			enums: demand.enums,
			helpers: helpers,
			specializations: specializations
		};
	}

	/**
	 * `retained` without the aliases only IR that leaves or is made again read (`LoweringFacts.releasedOwners`): that of a unit
	 * `selected` or `invalidated`, which this build types again, and of a member of an owner specialization it does not retain,
	 * whose IR the session still holds, once that specialization is released too. Retention alone does not tell a specialization
	 * leaves: after a restart it names none that a unit which is not typed again still asks for.
	 */
	static function releasingAliases(context:CompilationContext, retained:Null<RetainedFromPrevious>,
			selected:Map<String, Bool>, invalidated:Map<String, Bool>):Null<RetainedFromPrevious> {
		if (retained == null)
			return null;
		var classes = retained.classes;
		function reader(key:Int):OwnerReader {
			var name = IrSymbol.at(key).name, unit = LambdaName.outermost(name);
			if (selected.exists(unit) || invalidated.exists(unit) || invalidated.exists(name))
				return OwnerReader.Remade;
			if (!compiler.semantic.GeneratedNames.inOwnerSpecialization(unit))
				return OwnerReader.Kept;
			// The owner ends at the `>` before the member's name.
			var member = unit.findLast(">.");
			var owner = member == null ? unit : unit.slice(unit.utf8Bytes().textIndex(0), unit.indexAfter(member));
			return classes.exists(owner) ? OwnerReader.Kept : OwnerReader.MemberOf(owner);
		}
		retained.releasedAliases = context.session == null
			|| (Maps.isEmpty(selected)
			&& Maps.isEmpty(invalidated))
			? null : context.state.loweringFacts.releasedOwners(context.state.irGeneration,
			retained.declarations.genericOwnerAliases, reader);
		return retained;
	}

	/**
	 * `selected` with the functions of the modules the last build had (`ProgramUnitsMark`) and this one does not, but for their
	 * shared helpers and specializations, which stay while something that stays uses them. None is typed, so what they name and
	 * the shared helpers they used are no part of the program unless something else asks for them: retention leaves them to
	 * typing as it does the functions it types again.
	 */
	static function withFunctionsLeaving(session:SessionState, scope:Null<SessionScope>, modules:Array<String>,
			selected:Map<String, Bool>):Map<String, Bool> {
		var last = scope == null ? null : scope.programUnits;
		// The last build's modules are this one's: none left.
		if (last == null || last.sameBuilt(modules))
			return selected;
		var result:Null<Map<String, Bool>> = null, inBuild = new SymbolMap<Bool>();
		for (module in modules)
			inBuild.set(SymbolTable.intern(module), true);
		for (list in [last.built, last.joined])
			for (module in list) {
				var modSym = SymbolTable.intern(module),
					state = inBuild.exists(modSym) ? null : session.modules.get(module);
				inBuild.set(modSym, true);
				if (state != null)
					for (name => unit in state.units.all) {
						var fn = unit.typed;
						if (fn == null || selected.exists(name) || ModuleFunctionEdges.shared(fn)
							|| fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Specialization)
							continue;
						var made = result ?? selected.copy();
						made.set(name, true);
						result = made;
					}
			}
		return result ?? selected;
	}

	/**
	 * Generated specializations contribute outgoing requests only after a root reaches them. One is told by its name: a
	 * session restored from a store has not loaded the typed function of a unit it keeps (`fn` is null).
	 */
	static function isDemandRoot(unit:String, fn:Null<TypedFunction>, owners:Map<String, String>):Bool {
		if (compiler.semantic.GeneratedNames.isSpecialization(unit))
			return false;
		if (fn == null)
			return true;
		return fn.originKind != compiler.types.TypedAst.FunctionOriginKind.Specialization
			&& (fn.originKind != null || owners.exists(unit));
	}

	/**
	 * Whether `next` has the generated and specialized classes `last` has, by identity: every position holds the same object, or
	 * a source declaration's both times.
	 */
	static function sameGeneratedClasses(last:Array<compiler.types.TypedAst.TypedClass>,
			next:Array<compiler.types.TypedAst.TypedClass>):Bool {
		if (last.length != next.length)
			return false;
		function source(entry:compiler.types.TypedAst.TypedClass):Bool
			return entry.specializationOrigin == null && !ModuleFunctionEdges.generatedTypeName(entry.name);
		for (index in 0...next.length)
			if (last[index] != next[index] && !(source(last[index]) && source(next[index])))
				return false;
		return true;
	}

	static function checkRetained<T>(kind:String, indexed:Map<String, T>, scanned:Map<String, T>):Void {
		for (name => value in scanned)
			if (indexed.get(name) != value)
				throw new InternalError('Retention index missed or replaced $kind "$name"');
		for (name in indexed.keys())
			if (!scanned.exists(name))
				throw new InternalError('Retention index kept stale $kind "$name"');
	}

	/** A generic owner is typed as a whole. An invalidated method also invalidates the owner. */
	static function retainedOwners(session:Null<SessionScope>, classes:Array<compiler.types.TypedAst.TypedClass>,
			invalidated:Map<String, Bool>, facts:compiler.semantic.DeclarationFacts):Map<String, OwnerSpecialization> {
		var result:Map<String, OwnerSpecialization> = [];
		if (session == null)
			return result;
		function methodInvalidated(entry:compiler.types.TypedAst.TypedClass):Bool {
			for (method in entry.methods)
				if (invalidated.exists(method.name))
					return true;
			return false;
		}
		for (entry in classes) {
			if (entry.specializationOrigin == null || invalidated.exists(entry.name))
				continue;
			var specialization = session.ownerSpecializations.kept(IrSymbol.of(entry.name).id);
			if (specialization != null && specialization.typed == entry
				&& facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, entry.name))
				!= null
				&& !methodInvalidated(entry))
				result.set(entry.name, specialization);
		}
		return result;
	}

	/** The specializations the session kept, for the typer to take while nothing they read changed; null without a session. */
	static function previousSpecialization(session:Null<SessionScope>):Null<(String) -> Null<compiler.types.typing.RetainedFromPrevious.OwnerSpecialization>> {
		if (session == null)
			return null;
		var kept = session.ownerSpecializations;
		return name -> kept.kept(IrSymbol.of(name).id);
	}

	/**
	 * Incremental version of `retainedFromPrevious` for warm sessions: caches per-module helper/retention summaries and
	 * reference-counted roots on `SessionScope.retentionCache`. Refresh a summary when its module or units change.
	 * Returns null if an excluded unit's owning module cannot be resolved.
	 */
	/**
	 * Whether helper `name` (`fn`) is a unit a build may keep as the last one made it: one made apart from what asked for it
	 * (`UnitReads.standalone`). A function made with a helper, an enum interface adapter's method with its constructor, has no
	 * record of its own and is kept as that helper is.
	 */
	static function standaloneHelper(facts:compiler.semantic.DeclarationFacts, name:String,
			fn:compiler.types.TypedAst.TypedFunction):Bool {
		var unit = compiler.semantic.DeclarationFacts.FactAspect.Unit,
			record = facts.unitRecord(facts.existing(unit, name));
		var origin = fn.origin;
		if (record == null && origin != null)
			record = facts.unitRecord(facts.existing(unit, origin));
		return record != null && record.standalone;
	}

	static function retainedFromPreviousCached(context:CompilationContext, scope:SessionScope,
			previous:compiler.types.TypedDeclarations, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>,
			facts:compiler.semantic.DeclarationFacts, demand:RetentionDemand):Null<RetainedFromPrevious> {
		var session = context.state,
			cache = scope.retentionCache,
			unitAspect = compiler.semantic.DeclarationFacts.FactAspect.Unit;
		function resolveExcludedModules():Null<SymbolMap<Bool>> {
			var excluded = new SymbolMap<Bool>();
			function mark(name:String):Bool {
				var mod = owners.get(name);
				if (mod == null) {
					var id = facts.existing(unitAspect, name);
					var rec = id >= 0 ? facts.unitRecord(id) : null;
					if (rec != null)
						mod = rec.module;
				}
				if (mod == null)
					mod = UnitKind.module(name, owners);
				if (mod == null)
					return false;
				excluded.set(SymbolTable.intern(mod), true);
				return true;
			}
			for (name in selected.keys())
				if (!mark(name))
					return null;
			for (name in invalidated.keys())
				if (!mark(name))
					return null;
			return excluded;
		}
		var excludedModules = resolveExcludedModules();
		if (excludedModules == null)
			return null;

		function incSym(table:SymbolMap<Int>, key:SymbolId):Void {
			var current = table.get(key);
			table.set(key, current == null ? 1 : current + 1);
		}
		function decSym(table:SymbolMap<Int>, key:SymbolId):Void {
			var current = table.get(key);
			if (current == null || current <= 1)
				table.remove(key);
			else
				table.set(key, current - 1);
		}
		function incInt(table:Map<Int, Int>, key:Int):Void {
			var current = table.get(key);
			table.set(key, current == null ? 1 : current + 1);
		}
		function decInt(table:Map<Int, Int>, key:Int):Void {
			var current = table.get(key);
			if (current == null || current <= 1)
				table.remove(key);
			else
				table.set(key, current - 1);
		}
		function addModMember(table:SymbolMap<SymbolMap<Array<RetentionEntry>>>, key:SymbolId, moduleSym:SymbolId,
				entry:RetentionEntry, addedKeys:Array<SymbolId>, seenKeys:SymbolMap<Bool>):Void {
			var byMod = table.get(key);
			if (byMod == null) {
				byMod = new SymbolMap();
				table.set(key, byMod);
			}
			var list = byMod.get(moduleSym);
			if (list == null) {
				list = [];
				byMod.set(moduleSym, list);
			}
			list.push(entry);
			if (!seenKeys.exists(key)) {
				seenKeys.set(key, true);
				addedKeys.push(key);
			}
		}
		function removeModSummary(target:RetentionCache, moduleSym:SymbolId):Void {
			var old = target.summaries.get(moduleSym);
			if (old == null)
				return;
			target.summaries.remove(moduleSym);
			for (h in old.helpers)
				target.allHelpers.remove(h.symbol);
			for (key in old.ownerKeys) {
				var byMod = target.membersByOwner.get(key);
				if (byMod != null) {
					byMod.remove(moduleSym);
					if (byMod.isEmpty())
						target.membersByOwner.remove(key);
				}
			}
			for (key in old.enumKeys) {
				var byMod = target.membersByEnum.get(key);
				if (byMod != null) {
					byMod.remove(moduleSym);
					if (byMod.isEmpty())
						target.membersByEnum.remove(key);
				}
			}
			for (key in old.specKeys) {
				var byMod = target.membersBySpecialization.get(key);
				if (byMod != null) {
					byMod.remove(moduleSym);
					if (byMod.isEmpty())
						target.membersBySpecialization.remove(key);
				}
			}
			for (c in old.rootClasses)
				decSym(target.rootClassCounts, c);
			for (e in old.rootEnums)
				decSym(target.rootEnumCounts, e);
			for (s in old.rootSpecs)
				decInt(target.rootSpecCounts, s);
		}
		function indexModule(target:RetentionCache, module:String, moduleSym:SymbolId, state:ModuleState,
				hasKnown:Bool):Void {
			var modHelpers:Array<RetentionHelperEntry> = [];
			for (name in ModuleFunctionEdges.madeHelpers(state).keys()) {
				var fn = state.units.typed(name);
				if (fn != null) {
					var typedFn:TypedFunction = fn;
					if (standaloneHelper(facts, name, typedFn)) {
						var nameSym = SymbolTable.intern(name);
						modHelpers.push({symbol: nameSym, fn: typedFn});
						target.allHelpers.set(nameSym, typedFn);
					}
				}
			}
			var rootEntries:Array<RetentionEntry> = [],
				ownerKeys:Array<SymbolId> = [],
				enumKeys:Array<SymbolId> = [],
				specKeys:Array<SymbolId> = [],
				seenOwner = new SymbolMap<Bool>(),
				seenEnum = new SymbolMap<Bool>(),
				seenSpec = new SymbolMap<Bool>(),
				rootClasses:Array<SymbolId> = [],
				seenRootClass = new SymbolMap<Bool>(),
				rootEnums:Array<SymbolId> = [],
				seenRootEnum = new SymbolMap<Bool>(),
				specUnitIds:Array<Int> = [],
				rootSpecs:Array<Int> = [],
				seenRootSpec:Map<Int, Bool> = [];
			if (hasKnown) {
				for (_ => entry in ModuleFunctionEdges.retention(state, scope.unitIrFacts,
					previous.genericOwnerAliases)) {
					var hashSym = entry.enumHash == null ? SymbolId.NONE : SymbolTable.known(entry.enumHash),
						helperOf = hashSym.isNone() ? null : target.enumsByHash.get(hashSym);
					if (entry.owner != null)
						addModMember(target.membersByOwner, SymbolTable.intern(entry.owner), moduleSym, entry,
							ownerKeys, seenOwner);
					else if (helperOf != null)
						addModMember(target.membersByEnum, SymbolTable.intern(helperOf), moduleSym, entry, enumKeys,
							seenEnum);
					else if (entry.specialization != null)
						addModMember(target.membersBySpecialization, SymbolTable.intern(entry.specialization),
							moduleSym, entry, specKeys, seenSpec);
					else {
						var mentions = entry.mentions;
						if (mentions != null) {
							rootEntries.push(entry);
							for (cls in mentions.classes) {
								var clsSym = SymbolTable.intern(cls);
								if (target.known.exists(cls) && !seenRootClass.exists(clsSym)) {
									seenRootClass.set(clsSym, true);
									rootClasses.push(clsSym);
									incSym(target.rootClassCounts, clsSym);
								}
							}
							for (en in mentions.enums) {
								var enSym = SymbolTable.intern(en);
								if (target.knownEnums.exists(en) && !seenRootEnum.exists(enSym)) {
									seenRootEnum.set(enSym, true);
									rootEnums.push(enSym);
									incSym(target.rootEnumCounts, enSym);
								}
							}
						}
					}
				}
				var seenId:Map<Int, Bool> = [];
				for (id in facts.unitCandidates(module)) {
					var record = facts.unitRecord(id);
					if (record == null || !record.hasSpecializations || record.module != module || seenId.exists(id))
						continue;
					var unit = facts.name(id), fn = state.units.typed(unit);
					if (!isDemandRoot(unit, fn, owners))
						continue;
					seenId.set(id, true);
					specUnitIds.push(id);
					for (s in 0...record.specializationCount) {
						var factId = record.specializationAt(s);
						if (!seenRootSpec.exists(factId)) {
							seenRootSpec.set(factId, true);
							rootSpecs.push(factId);
							incInt(target.rootSpecCounts, factId);
						}
					}
				}
			}
			target.moduleStates.set(moduleSym, {
				state: state,
				unitsVersion: state.units.version,
				recordsVersion: facts.unitRecordsVersion(module)
			});
			if (modHelpers.length > 0 || rootEntries.length > 0 || ownerKeys.length > 0 || enumKeys.length > 0
				|| specKeys.length > 0 || specUnitIds.length > 0)
				target.summaries.set(moduleSym, {
					helpers: modHelpers,
					rootEntries: rootEntries,
					ownerKeys: ownerKeys,
					enumKeys: enumKeys,
					specKeys: specKeys,
					rootClasses: rootClasses,
					rootEnums: rootEnums,
					specUnitIds: specUnitIds,
					rootSpecs: rootSpecs
				});
		}

		var needRebuild = cache == null
			|| cache.declarationsChangedAt != facts.declarationsChangedAt
			|| !SessionState.sameDependencies(cache.moduleOrder, modules);
		var refreshedHelperMods:Null<Map<String, Bool>> = null;
		if (!needRebuild && cache != null && cache.declarations != previous) {
			var knownCount = 0, nextSpecialized:Array<compiler.types.TypedAst.TypedClass> = [];
			var unchanged = sameGeneratedClasses(cache.declarations.classes, previous.classes);
			if (unchanged) {
				knownCount = cache.knownCount;
				nextSpecialized = cache.specializedClasses;
			}
			for (entry in unchanged ? [] : previous.classes)
				if (entry.specializationOrigin != null) {
					if (!cache.known.exists(entry.name)) {
						needRebuild = true;
						break;
					}
					knownCount++;
					nextSpecialized.push(entry);
				} else if (ModuleFunctionEdges.generatedTypeName(entry.name)) {
					if (!cache.known.exists(entry.name)) {
						needRebuild = true;
						break;
					}
					knownCount++;
				}
			if (!needRebuild && knownCount != cache.knownCount)
				needRebuild = true;
			if (!needRebuild) {
				var enumCount = 0;
				for (entry in previous.enums)
					if (entry.specializationOrigin != null) {
						if (!cache.knownEnums.exists(entry.name)) {
							needRebuild = true;
							break;
						}
						enumCount++;
					}
				if (!needRebuild && enumCount != cache.knownEnumCount)
					needRebuild = true;
			}
			if (!needRebuild) {
				cache.declarations = previous;
				cache.specializedClasses = nextSpecialized;
			}
		}
		var activeCache:RetentionCache;
		if (needRebuild || cache == null) {
			var specializedClasses:Array<compiler.types.TypedAst.TypedClass> = [],
				known:Map<String, Bool> = [],
				knownCount = 0,
				knownEnums:Map<String, Bool> = [],
				knownEnumCount = 0,
				enumsByHash = new SymbolMap<String>();
			for (entry in previous.classes) {
				if (entry.specializationOrigin != null) {
					specializedClasses.push(entry);
					if (!known.exists(entry.name)) {
						known.set(entry.name, true);
						knownCount++;
					}
				} else if (ModuleFunctionEdges.generatedTypeName(entry.name)) {
					if (!known.exists(entry.name)) {
						known.set(entry.name, true);
						knownCount++;
					}
				}
			}
			for (entry in previous.enums)
				if (entry.specializationOrigin != null) {
					if (!knownEnums.exists(entry.name)) {
						knownEnums.set(entry.name, true);
						knownEnumCount++;
					}
					var hash = EnumRuntimeType.specializationHash(entry.name);
					if (hash != null)
						enumsByHash.set(SymbolTable.intern(hash), entry.name);
				}
			var hasKnown = !Maps.isEmpty(known) || !Maps.isEmpty(knownEnums);
			var next = new RetentionCache(previous, facts.declarationsChangedAt, modules.copy(),
				specializedClasses, known, knownCount, knownEnums, knownEnumCount, enumsByHash);
			for (module in modules) {
				var state = session.modules.get(module);
				if (state != null)
					indexModule(next, module, SymbolTable.intern(module), state, hasKnown);
			}
			activeCache = next;
			scope.retentionCache = activeCache;
		} else {
			activeCache = cache;
			var hasKnown = !Maps.isEmpty(activeCache.known) || !Maps.isEmpty(activeCache.knownEnums);
			for (index in 0...modules.length) {
				var module = modules[index],
					modSym = activeCache.moduleSymbols[index],
					state = session.modules.get(module),
					indexed = activeCache.moduleStates.get(modSym);
				if (state == null ? indexed == null : indexed != null && indexed.state == state
					&& indexed.unitsVersion == state.units.version
					&& indexed.recordsVersion == facts.unitRecordsVersion(module))
					continue;
				removeModSummary(activeCache, modSym);
				var baseline = activeCache.baseline;
				if (baseline != null && !baseline.leftOut.exists(modSym))
					activeCache.baseline = null;
				activeCache.helperCallsByModule.remove(module);
				if (refreshedHelperMods == null)
					refreshedHelperMods = [];
				refreshedHelperMods.set(module, true);
				if (state != null)
					indexModule(activeCache, module, modSym, state, hasKnown);
				else
					activeCache.moduleStates.remove(modSym);
			}
		}

		var helpers:Map<String, compiler.types.TypedAst.TypedFunction> = [];
		for (sym => fn in activeCache.allHelpers) {
			var name = sym.name();
			if (!selected.exists(name) && !invalidated.exists(name)
				&& (fn.origin == null || !invalidated.exists(fn.origin)))
				helpers.set(name, fn);
		}

		var specializations = retainedOwners(scope, activeCache.specializedClasses, invalidated, facts);
		if (Maps.isEmpty(activeCache.known) && Maps.isEmpty(activeCache.knownEnums))
			return {
				declarations: previous,
				classes: demand.classes,
				enums: demand.enums,
				helpers: helpers,
				specializations: specializations
			};

		// A shared helper is held by its subject's module, not by the code that uses it: one that code typed again used counts only
		// where something that stays still uses it, so its module's entries are filtered one by one as the typed modules' are.
		var usedAgain = ModuleFunctionEdges.usedByTypedAgain(session.modules,
			selectedModules(selected, owners, session.declarationFacts).keys(),
			(holder, name) -> typedAgainIn(holder, selected, name), facts, scope.unitIrFacts);
		for (holder in usedAgain)
			excludedModules.set(SymbolTable.intern(holder), true);
		var anySelected = !Maps.isEmpty(selected),
			calledAgain = helpersMadeAgain(session, modules, selected, invalidated, owners, scope.unitIrFacts,
				activeCache,
				excludedModules, anySelected, refreshedHelperMods, context.options.checkReuse, usedAgain);
		dropUnretainedNonStandaloneHelpers(facts, helpers, calledAgain);

		var excluded:SymbolMap<Bool> = excludedModules;
		function members(kind:RetentionGroup, key:String, into:Array<RetentionEntry>):Void {
			var keySym = SymbolTable.known(key);
			if (keySym.isNone())
				return;
			var byMod = switch kind {
				case Owner: activeCache.membersByOwner.get(keySym);
				case EnumHelper: activeCache.membersByEnum.get(keySym);
				case Specialization: activeCache.membersBySpecialization.get(keySym);
			};
			if (byMod != null)
				// By key: a pass over the entries would make a pair for each module of each retained type.
				for (modSym in byMod.keys()) {
					var entries = byMod.get(modSym);
					if (entries == null)
						continue;
					var holder = anySelected && excluded.exists(modSym) ? session.modules.get(modSym.name()) : null;
					for (member in entries)
						if (holder == null || !typedAgainIn(holder, selected, member.name))
							into.push(member);
				}
		}

		var baseline = activeCache.baseline;
		if (baseline == null || !allIn(excluded, baseline.leftOut)) {
			// A module indexed again in this build is likely to be in the next too: it holds shared units, which every build
			// publishes again.
			var leftOut = excluded.copy();
			if (refreshedHelperMods != null)
				for (module in refreshedHelperMods.keys())
					leftOut.set(SymbolTable.intern(module), true);
			baseline = baselineDemand(activeCache, leftOut, facts);
			activeCache.baseline = baseline;
		}
		demand.resume(baseline);
		// The left out modules' members of what the baseline already retains or reaches: it drained only the others'.
		for (modSym in baseline.leftOut.keys()) {
			var summary = activeCache.summaries.get(modSym);
			if (summary == null)
				continue;
			var holder = anySelected && excluded.exists(modSym) ? session.modules.get(modSym.name()) : null;
			function add(table:SymbolMap<SymbolMap<Array<RetentionEntry>>>, key:SymbolId):Void {
				var entries = table.get(key)?.get(modSym), typing = holder;
				if (entries != null)
					for (member in entries)
						if (typing == null || !typedAgainIn(typing, selected, member.name))
							demand.entries.push(member);
			}
			for (key in summary.ownerKeys)
				if (demand.retainsClass(key.name()))
					add(activeCache.membersByOwner, key);
			for (key in summary.enumKeys)
				if (demand.retainsEnum(key.name()))
					add(activeCache.membersByEnum, key);
			for (key in summary.specKeys)
				if (demand.reaches(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, key.name())))
					add(activeCache.membersBySpecialization, key);
		}
		// The roots of those this build does not exclude count whole, as every other module's do.
		for (modSym in baseline.leftOut.keys()) {
			var summary = activeCache.summaries.get(modSym);
			if (summary == null || excluded.exists(modSym))
				continue;
			for (c in summary.rootClasses)
				demand.retain(c.name());
			for (e in summary.rootEnums)
				demand.retainEnum(e.name());
			for (spec in summary.rootSpecs)
				demand.request(spec);
		}
		// Apply exact per-entry filtering for the excluded module(s).
		for (modSym in excludedModules.keys()) {
			var summary = activeCache.summaries.get(modSym), state = session.modules.get(modSym.name());
			if (summary == null || state == null)
				continue;
			for (entry in summary.rootEntries) {
				if (anySelected && typedAgainIn(state, selected, entry.name))
					continue;
				var entrySym = SymbolTable.known(entry.name);
				if (!entrySym.isNone() && calledAgain.get(entrySym) == false)
					continue;
				demand.entries.push(entry);
			}
			for (id in summary.specUnitIds) {
				var record = facts.unitRecord(id);
				if (record == null || !record.hasSpecializations)
					continue;
				var unit = facts.name(id);
				if (selected.exists(unit) || invalidated.exists(unit))
					continue;
				demand.requests(record);
			}
		}
		demand.drain(activeCache.known, activeCache.knownEnums, members);
		return {
			declarations: previous,
			classes: demand.classes,
			enums: demand.enums,
			helpers: helpers,
			specializations: specializations
		};
	}

	static function allIn(names:SymbolMap<Bool>, set:SymbolMap<Bool>):Bool {
		for (key in names.keys())
			if (!set.exists(key))
				return false;
		return true;
	}

	/** What the roots and members of every module of `cache` but the `leftOut` ones retain (`RetentionBaseline`). */
	static function baselineDemand(cache:RetentionCache, leftOut:SymbolMap<Bool>,
			facts:compiler.semantic.DeclarationFacts):RetentionDemand.RetentionBaseline {
		var demand = new RetentionDemand(facts);
		demand.followOnly(module -> {
			var symbol = SymbolTable.known(module);
			return !symbol.isNone() && cache.moduleStates.exists(symbol) && !leftOut.exists(symbol);
		});
		// A root counts when a module that is not left out has it.
		var leftClassCounts = new SymbolMap<Int>(),
			leftEnumCounts = new SymbolMap<Int>(),
			leftSpecCounts:Map<Int, Int> = [];
		for (modSym in leftOut.keys()) {
			var summary = cache.summaries.get(modSym);
			if (summary == null)
				continue;
			for (c in summary.rootClasses)
				leftClassCounts.set(c, (leftClassCounts.get(c) ?? 0) + 1);
			for (e in summary.rootEnums)
				leftEnumCounts.set(e, (leftEnumCounts.get(e) ?? 0) + 1);
			for (spec in summary.rootSpecs)
				leftSpecCounts.set(spec, (leftSpecCounts.get(spec) ?? 0) + 1);
		}
		for (classSym => count in cache.rootClassCounts)
			if (count > (leftClassCounts.get(classSym) ?? 0))
				demand.retain(classSym.name());
		for (enumSym => count in cache.rootEnumCounts)
			if (count > (leftEnumCounts.get(enumSym) ?? 0))
				demand.retainEnum(enumSym.name());
		for (factId => count in cache.rootSpecCounts)
			if (count > (leftSpecCounts.get(factId) ?? 0))
				demand.request(factId);
		demand.drain(cache.known, cache.knownEnums, (kind, key, into) -> {
			var keySym = SymbolTable.known(key);
			if (keySym.isNone())
				return;
			var byMod = switch kind {
				case Owner: cache.membersByOwner.get(keySym);
				case EnumHelper: cache.membersByEnum.get(keySym);
				case Specialization: cache.membersBySpecialization.get(keySym);
			};
			if (byMod != null)
				for (modSym in byMod.keys()) {
					var entries = leftOut.exists(modSym) ? null : byMod.get(modSym);
					if (entries != null)
						for (member in entries)
							into.push(member);
				}
		});
		return demand.drained(leftOut);
	}

	/**
	 * Drops from `helpers` any unretained helper (`calledAgain == false`) that reaches, through its `Unit` reads, another
	 * unretained helper which is not standalone: reusing the outer helper would skip typing the inner one, losing the
	 * generated types that `retainedFromPrevious` did not retain for it.
	 */
	static function dropUnretainedNonStandaloneHelpers(facts:compiler.semantic.DeclarationFacts,
			helpers:Map<String, compiler.types.TypedAst.TypedFunction>, calledAgain:SymbolMap<Bool>):Void {
		if (calledAgain.isEmpty())
			return;
		var unitAspect = compiler.semantic.DeclarationFacts.FactAspect.Unit;
		var toRemove:Array<String> = [];
		for (nameSym => kept in calledAgain) {
			if (kept)
				continue;
			var name = nameSym.name();
			if (!helpers.exists(name))
				continue;
			var rootId = facts.existing(unitAspect, name);
			if (rootId < 0)
				continue;
			var seen:Map<Int, Bool> = [rootId => true],
				stack:Array<Int> = [rootId],
				unsafe = false;
			while (stack.length > 0 && !unsafe) {
				var id = stack.pop();
				if (id == null)
					break;
				var record = facts.unitRecord(id);
				if (record == null)
					continue;
				for (i in 0...record.readCount) {
					var fact = record.readAt(i);
					if (facts.aspect(fact) != unitAspect || seen.exists(fact))
						continue;
					var calleeSym = SymbolTable.known(facts.name(fact));
					if (calleeSym.isNone() || calledAgain.get(calleeSym) != false)
						continue;
					var calleeRecord = facts.unitRecord(fact);
					if (calleeRecord == null || !calleeRecord.standalone) {
						unsafe = true;
						break;
					}
					seen.set(fact, true);
					stack.push(fact);
				}
			}
			if (unsafe)
				toRemove.push(name);
		}
		for (name in toRemove)
			helpers.remove(name);
	}

	/**
	 * The helpers made for a function this build types again, directly or for such a helper, and the shared helpers such a function
	 * used (`ModuleFunctionEdges.usedByTypedAgain`), each with whether it still counts for `retainedFromPrevious`. Typing the function
	 * makes the helper again if it still asks for it, and asks then for what the helper names; otherwise the prune keeps the helper
	 * only for a unit that stays and asked for it (`ProgramUnits`, after typing), which before typing `ModuleFunctionEdges.stillCalled`
	 * estimates from the calls, so only then does it count before typing. A helper made for a function is held by its module, so
	 * only the modules of the functions typed again are read for those.
	 */
	static function helpersMadeAgain(session:SessionState, modules:Array<String>, selected:Map<String, Bool>,
			invalidated:Map<String, Bool>, owners:Map<String, String>,
			irFacts:Null<compiler.ir.reuse.IrFunctionValues<ModuleFunctionEdges.UnitIrFacts>>, ?cache:RetentionCache,
			?excludedModules:SymbolMap<Bool>, anySelected:Bool = false,
			?refreshedHelperMods:Map<String, Bool>, checkReuse:Bool = false,
			?usedAgain:Map<String, String>):SymbolMap<Bool> {
		var result = new SymbolMap<Bool>(), holders = selectedModules(selected, owners, session.declarationFacts);
		for (module in holders.keys()) {
			var state = session.modules.get(module);
			if (state == null)
				continue;
			var modState:ModuleState = state;
			function madeAgain(fn:compiler.types.TypedAst.TypedFunction):Bool {
				var origin = fn.origin;
				if (fn.originKind != compiler.types.TypedAst.FunctionOriginKind.Helper || origin == null)
					return false;
				if (typedAgainIn(modState, selected, origin))
					return true;
				var parent = modState.units.typed(origin);
				return parent != null && madeAgain(parent);
			}
			for (name => unit in state.units.all) {
				var fn = unit.typed;
				if (fn == null)
					continue;
				if (madeAgain(fn))
					result.set(SymbolTable.intern(name), false);
			}
		}
		if (usedAgain == null)
			usedAgain = ModuleFunctionEdges.usedByTypedAgain(session.modules, holders.keys(),
				(holder, name) -> typedAgainIn(holder, selected, name), session.declarationFacts, irFacts);
		for (helper in usedAgain.keys())
			result.set(SymbolTable.intern(helper), false);
		if (!result.isEmpty()) {
			var needsStillCalled = checkReuse || cache == null || excludedModules == null;
			if (!needsStillCalled && cache != null && excludedModules != null) {
				for (modSym in excludedModules.keys()) {
					var summary = cache.summaries.get(modSym), state = session.modules.get(modSym.name());
					if (summary == null || state == null)
						continue;
					for (entry in summary.rootEntries) {
						var entrySym = SymbolTable.known(entry.name);
						if (!(anySelected && typedAgainIn(state, selected, entry.name))
							&& !entrySym.isNone() && result.exists(entrySym)) {
							needsStillCalled = true;
							break;
						}
					}
					if (needsStillCalled)
						break;
				}
			}
			if (needsStillCalled) {
				var called = cache != null ? ModuleFunctionEdges.stillCalledCached(session.modules, modules.copy(),
					(holder, name) -> typedAgainIn(holder, selected, name), owners, invalidated,
					session.declarationFacts, irFacts, cache.helperCallsByModule,
					refreshedHelperMods) : ModuleFunctionEdges.stillCalled(session.modules, modules.copy(),
					(holder, name) -> typedAgainIn(holder, selected, name), owners, invalidated,
					session.declarationFacts, irFacts);
				if (checkReuse && cache != null) {
					var fresh = ModuleFunctionEdges.stillCalled(session.modules, modules.copy(),
						(holder, name) -> typedAgainIn(holder, selected, name), owners, invalidated,
						session.declarationFacts, irFacts);
					for (key in called.keys())
						if (!fresh.exists(key))
							throw new InternalError('--check-reuse: cached stillCalled kept "$key" which fresh does not');
					for (key in fresh.keys())
						if (!called.exists(key))
							throw new InternalError('--check-reuse: cached stillCalled missed "$key" which fresh keeps');
				}
				for (name in called.keys()) {
					var nameSym = SymbolTable.known(name);
					if (!nameSym.isNone() && result.exists(nameSym))
						result.set(nameSym, true);
				}
			}
		}
		return result;
	}

	/** The modules holding the functions of `selected`, also those of a module the program no longer has (by their records). */
	static function selectedModules(selected:Map<String, Bool>, owners:Map<String, String>,
			facts:compiler.semantic.DeclarationFacts):Map<String, Bool> {
		var modules:Map<String, Bool> = [];
		for (name in selected.keys()) {
			var module = UnitKind.module(name, owners);
			if (module == null) {
				var record = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, name));
				if (record != null)
					module = record.module;
			}
			if (module != null)
				modules.set(module, true);
		}
		return modules;
	}

	/**
	 * Whether `name`, a function `state` holds, is typed again before retention's question is answered: it is selected, or it is
	 * made with a body that is (a dispatch entry, a lambda), so that what it names is asked for while that body is typed.
	 */
	static function typedAgainIn(state:ModuleState, selected:Map<String, Bool>, name:String):Bool {
		if (selected.exists(name))
			return true;
		var target = compiler.types.typing.calls.DefaultArguments.dispatchTarget(name);
		if (target != null)
			return typedAgainIn(state, selected, target);
		var fn = state.units.typed(name);
		return fn != null && fn.originKind == compiler.types.TypedAst.FunctionOriginKind.Lambda && fn.origin != null
			&& typedAgainIn(state, selected, fn.origin);
	}

	/** Body-only semantic reuse keeps every previous declaration, so it is valid only for an identical declaration set. */
	/**
	 * `sameDeclarations` of the last program and `current`. Where the last program is current with the canonical classes and
	 * functions (`WarmLineage`), only those assembly replaced can differ; `check` (`--check-reuse`) compares every one.
	 */
	static function keepsDeclarationNames(previous:SemanticProgram, current:AstProgram,
			delta:Null<compiler.semantic.WarmLineage.CanonicalDelta>, check:Bool):Bool {
		var classes = previous.warm.canonicalClasses, functions = previous.warm.canonicalFunctions;
		var changedClasses:Null<Array<Int>> = classes == null ? null : classes == current.classes ? [] : delta != null
			&& delta.baseClasses == classes && delta.classes == current.classes ? delta.changedClasses : null;
		var changedFunctions:Null<Array<Int>> = functions == null ? null : functions == current.functions
			? [] : delta != null
			&& delta.baseFunctions == functions && delta.functions == current.functions ? delta.changedFunctions : null;
		if (changedClasses == null || changedFunctions == null)
			return sameDeclarations(previous.program, current);
		var program = previous.program, same = true;
		for (index in changedClasses)
			if (program.classes[index].name != current.classes[index].name
				|| !compiler.types.TypeDescriptorContents.keepsMemberOrder(program.classes[index],
				current.classes[index])) {
				same = false;
				break;
			}
		if (same)
			for (index in changedFunctions)
				if (program.functions[index].name != current.functions[index].name) {
					same = false;
					break;
				}
		same = same && sameTypeDeclarations(program, current);
		if (check && same != sameDeclarations(program, current))
			throw new InternalError("--check-reuse: the changed declarations do not tell whether the program declares the same");
		return same;
	}

	static function sameDeclarations(previous:AstProgram, current:AstProgram):Bool
		return sameTypeDeclarations(previous, current) && sameNamedDecls(previous.classes, current.classes,
			decl -> decl.name)
			&& sameMemberOrders(previous.classes, current.classes)
			&& sameNamedDecls(previous.functions, current.functions, decl -> decl.name);

	/** `sameDeclarations` but for the classes and functions. */
	static function sameTypeDeclarations(previous:AstProgram, current:AstProgram):Bool {
		// Structural type signatures ignore field order and metadata, which the codec reads from the declaration.
		if (previous.aliases != current.aliases) {
			if (previous.aliases.length != current.aliases.length)
				return false;
			for (index in 0...current.aliases.length)
				if (previous.aliases[index] != current.aliases[index]
					&& !compiler.syntax.CanonicalDigest.sameAliases(previous.aliases[index], current.aliases[index],
					PositionsCount.Ignored))
					return false;
		}
		if (!sameNamedDecls(previous.enums, current.enums, decl -> decl.name))
			return false;
		if (previous.abstracts != current.abstracts) {
			if (!sameNamedDecls(previous.abstracts, current.abstracts, decl -> decl.name))
				return false;
			var sameValuesOrder = previous.abstracts.length == current.abstracts.length;
			if (sameValuesOrder)
				for (i in 0...current.abstracts.length)
					if (previous.abstracts[i].name != current.abstracts[i].name
						|| (previous.abstracts[i].values != null) != (current.abstracts[i].values != null)) {
						sameValuesOrder = false;
						break;
					}
			if (!sameValuesOrder
				&& !sameNames([for (decl in previous.abstracts) if (decl.values != null) decl.name],
				[for (decl in current.abstracts) if (decl.values != null) decl.name]))
				return false;
		}
		return sameNamedDecls(previous.interfaces, current.interfaces, decl -> decl.name);
	}

	/**
	 * Whether each class of `current` lists its members in the order `previous` does. The prints leave the order out, as members
	 * are found by name, but the runtime descriptors and object tables are made from the declarations in it.
	 */
	static function sameMemberOrders(previous:Array<AstClass>, current:Array<AstClass>):Bool {
		if (previous == current)
			return true;
		var byName:Null<SymbolMap<AstClass>> = null;
		for (index in 0...current.length) {
			var decl = current[index], before:Null<AstClass> = previous[index];
			if (before == decl)
				continue;
			if (before == null || before.name != decl.name) {
				var named = byName;
				if (named == null) {
					named = new SymbolMap<AstClass>();
					for (other in previous)
						named.set(SymbolTable.intern(other.name), other);
					byName = named;
				}
				before = named.get(SymbolTable.intern(decl.name));
			}
			if (before == null || !compiler.types.TypeDescriptorContents.keepsMemberOrder(before, decl))
				return false;
		}
		return true;
	}

	static function sameNamedDecls<T>(previous:Array<T>, current:Array<T>, nameOf:(T) -> String):Bool {
		if (previous == current)
			return true;
		if (previous.length != current.length)
			return false;
		var inOrder = true;
		for (index in 0...current.length)
			if (nameOf(previous[index]) != nameOf(current[index])) {
				inOrder = false;
				break;
			}
		if (inOrder)
			return true;
		var known = new SymbolMap<Bool>();
		for (decl in previous)
			known.set(SymbolTable.intern(nameOf(decl)), true);
		for (decl in current) {
			var sym = SymbolTable.known(nameOf(decl));
			if (sym.isNone() || !known.exists(sym))
				return false;
		}
		return true;
	}

	static function sameNames(previous:Array<String>, current:Array<String>):Bool {
		if (previous.length != current.length)
			return false;
		var known = new SymbolMap<Bool>();
		for (name in previous)
			known.set(SymbolTable.intern(name), true);
		for (name in current) {
			var sym = SymbolTable.known(name);
			if (sym.isNone() || !known.exists(sym))
				return false;
		}
		return true;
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
		if (dependencies.length == 0)
			return;
		var program = new SymbolMap<Bool>();
		for (name in names)
			program.set(SymbolTable.intern(name), true);
		// The answer is the module's, whichever function calls it: each is looked at once.
		var checked:Map<String, Bool> = [];
		for (dependency in dependencies) {
			if (checked.exists(dependency.target))
				continue;
			checked.set(dependency.target, true);
			if (!compiler.runtime.RuntimeType.isTypedDependency(dependency.target))
				throw new InternalError('Typing made "${dependency.functionName}" call "${dependency.target}", which RuntimeType does not declare, so the graph does not add it');
			// Only targets without native dynamic objects (Wasm) call the stdlib's class; elsewhere the dependency is unused.
			if (dependency.target == StdlibNames.DYNAMIC_OBJECT && !context.isWasmTarget())
				continue;
			var module = context.moduleAnalyzer.loadSourceModuleDependency(dependency.target),
				modSym = module == null ? SymbolId.NONE : SymbolTable.known(module);
			if (module == null || modSym.isNone() || !program.exists(modSym))
				throw new InternalError('Module "${dependency.target}", which typing made "${dependency.functionName}" call, is not in the program');
		}
	}

	static function indexTypedInitializers(context:CompilationContext, typed:TypedProgram,
			reindexedModules:Map<String, Bool>):Void {
		var models = modelsByClass(context, reindexedModules);
		for (classDecl in typed.classes) {
			var classSym = SymbolTable.known(classDecl.name),
				owning = classSym.isNone() ? null : models.get(classSym);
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
			modules:Map<String, Bool>):SymbolMap<Array<compiler.semantic.SemanticModel>> {
		var result = new SymbolMap<Array<compiler.semantic.SemanticModel>>();
		for (module in modules.keys()) {
			var state = context.state.modules.get(module),
				model = state == null ? null : state.semanticModel;
			if (model == null)
				continue;
			for (classDecl in model.program.classes) {
				var nameSym = SymbolTable.intern(ModuleCanonicalizer.typePath(module, model.program.packageName,
					classDecl.name, classDecl.visibility)),
					owning = result.get(nameSym);
				if (owning == null)
					result.set(nameSym, [model]);
				else if (owning.indexOf(model) < 0)
					owning.push(model);
			}
		}
		return result;
	}

	static inline function now():Float
		return Clock.unixTime() * 1000.0;

	static inline function checkCancelled(token:Null<CancellationToken>):Void
		if (token != null)
			token.check();
}
