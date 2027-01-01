package compiler.types.typing;

import compiler.core.AllocationMeter;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Maps;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.core.UnresolvedNameKind;
import compiler.ffi.NativeLayout;
import compiler.semantic.DeclarationLifecycle.DeclarationStage;
import compiler.semantic.SemanticProgram;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.StructProperties;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.NativeConvention;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedNative;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;
import compiler.types.typing.TypingMetrics.MeasuredTypedProgram;
import compiler.types.typing.enums.EnumAbstractValues;
import compiler.types.typing.enums.EnumConformanceMethods;
import compiler.types.typing.enums.EnumDynamicBox;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.enums.EnumInterfaceAdapter;
import compiler.types.typing.enums.EnumRuntimeType;
import compiler.types.typing.enums.EnumTextGenerator;
import compiler.types.typing.enums.RawEnumGenerator;
import compiler.types.typing.generators.CompareGenerator;
import compiler.types.typing.generators.FlagsGenerator;
import compiler.types.typing.generators.HashGenerator;
import compiler.types.typing.generators.JsonSchemaGenerator;
import compiler.types.typing.generators.TypeInfoGenerator;
import compiler.types.typing.generators.ValueEqualityGenerator;
import compiler.types.typing.generators.WireCodecGenerator;
import compiler.types.typing.keypaths.KeyPathRuntime;
import std.time.Clock;

/** Insertion indices in `keptTyped` for unkept modules when typing a lazily materialized `SemanticProgram` (ADR 0025, F5.3c). */
typedef LazyDeclarationSlots = {
	final classBefore:Map<String, Int>;
	final enumBefore:Map<String, Int>;
	final interfaceBefore:Map<String, Int>;
}

/** An interface's default method a build checks (`ProgramTyper.checkDefaults`), from the build's own declaration of the interface. */
typedef SelectedDefault = {
	final contract:compiler.syntax.Ast.AstInterface;
	final method:AstFunction;
}

/**
 * What a warm build takes of the declarations from the session: each module's declaration keys, and the signatures of unannotated
 * functions an earlier build typed (`ModuleSessionRecord.inferredSignatures`), which it gives the functions it does not type again
 * (`DeclarationTypeTable.seedFunctions`). With `check` (`--check-reuse`), the keys are compared with keys made from the whole
 * program, and each seeded signature is typed again on its first read and compared.
 */
typedef KeptDeclarations = {
	/** Only reachability is needed after registration unless the program has a parallel safety audit. */
	final ?discardTypedBodies:Bool;

	/** The declaration keys the session keeps for each module of the program (`SessionState.declarationKeys`). */
	final moduleKeys:Array<DeclarationKeys.ModuleDeclarationKeys>;

	/** The signature an earlier build gave the unannotated function of a key, which a function this build does not type keeps. */
	final signature:(String) -> Null<compiler.types.DeclarationTypes.InferredSignature>;

	/** `--check-reuse`: what is kept is compared with what this build makes afresh. */
	final check:Bool;

	/**
	 * The uses an earlier build made of a declaration's types (`ProgramTypeUses`), by the declaration's name, and where this build
	 * keeps the ones it registers; null in a compile that keeps no session.
	 */
	final typeUses:Null<(String) -> Null<ProgramTypeUses>>;

	final keepTypeUses:Null<(String, ProgramTypeUses) -> Void>;

	/** The body `name` as an earlier build of the session typed it, which this build keeps without typing it; null if none. */
	final keptFunction:(String) -> Null<TypedFunction>;

	/** A diagnostics-only restart also keeps verified bodies without lowered code. */
	final ?checkedBody:(String) -> Bool;

	/**
	 * In a build that restored compilation units: visits a kept function and what it reaches that no walk followed yet
	 * (`compiler.compilation.ProgramUnits.RestoredReach`). An earlier build of a session typed what the bodies it kept reach.
	 */
	final ?followRestored:Null<(String, String -> Void) -> Void>;

	/** Whether the program declares the function `name` (a body or an extern), which the build's own tables answer. */
	final declares:(String) -> Bool;

	/** Optional session cache for `@:parallel` closure scanning across unchanged `TypedFunction` values. */
	final ?parallelCache:compiler.types.analysis.ParallelSafetyChecker.ParallelSafetyCache;

	/** Cached non-empty registration indices across pure body edits (`TypedProgramAssembler.KeptRegistrationSummary`). */
	final ?registrationSummary:TypedProgramAssembler.KeptRegistrationSummary;

	final ?keepRegistrationSummary:(TypedProgramAssembler.KeptRegistrationSummary) -> Void;

	/**
	 * What each unit of the last build's program reached of owner specializations' members (`SpecializationMembers`,
	 * `ProgramUnitsMark.unitNotes`), which this build takes for the units it keeps without typing them again.
	 */
	final ?memberDemands:Null<Map<String, Array<String>>>;

	/** Pre-computed ref-counted notes across non-owner-member `memberDemands` entries (`ProgramUnitsMark.nonWaitingNoteCounts`). */
	final ?memberNoteSummary:Null<compiler.compilation.ProgramUnits.MemberNoteSummary>;

	/**
	 * Visits functions restored from disk (`StoredModules`) when no in-memory `memberDemands` exists yet, so
	 * specialization member demands of unchanged restored bodies are still accounted for during partial builds.
	 */
	final ?forEachKeptFunction:Null<(TypedFunction -> Void) -> Void>;
}

/** An owner specialization whose members are typed as code reaches them (`SpecializationMembers`). */
typedef DemandOwner = {
	final declaration:AstClass;
	final request:compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation;

	/** The members it has, by name. */
	final members:SymbolMap<Bool>;

	/** Where `typedClasses` has it. */
	final index:Int;

	/** Where the build's owner specializations (`ownerSpecializations`) have it, or -1. */
	var record:Int;
}

/** Coordinates the program-level typing phases and their lifecycle transitions. */
@:allow(compiler.types.typing)
class ProgramTyper implements DeclarationTypeTable.DeclarationTyping {
	final bodyTyper:BodyTyper;
	final session:TypingSession;
	final externTyper:ExternTyper;
	final assembler:TypedProgramAssembler;

	/** Type bodies and field initializers last declared first; see `CompileOptions.reverseTypingOrder`. */
	final reverseTypingOrder:Bool;

	/** Whether every member of an owner specialization is typed (`TypingRequest.everyMember`). */
	final everyMember:Bool;

	/** The bodies the program being typed types again (null: all), which `typeInferredFunction` keeps for their slots. */
	var selectedBodies:Null<Map<String, Bool>> = null;

	/** The bodies an earlier build typed that this one keeps (`KeptDeclarations.keptFunction`); null in a compile without one. */
	var keptFunction:Null<(String) -> Null<TypedFunction>> = null;
	var checkedBody:Null<(String) -> Bool> = null;

	/**
	 * The methods of the specializations this build keeps as the last one typed them: what they reach was typed with them, so
	 * `typeReachedBodies` does not walk them.
	 */
	final keptSpecializationMethods:Map<String, Bool> = [];

	/**
	 * What the program reaches of owner specializations' members (`SpecializationMembers`): the notes of the code this build typed,
	 * and those of the units the last build's program kept (`KeptDeclarations.memberDemands`).
	 */
	var memberNotes:SymbolMap<Bool> = new SymbolMap();

	/** The owner specializations of this build whose members are on demand, by name. */
	final demandOwners:SymbolMap<DemandOwner> = new SymbolMap();

	/** How many of the build's functions, and which generated ones, were read for `memberNotes`. */
	var memberWalked = 0;

	final memberWalkedGenerated:SymbolMap<Bool> = new SymbolMap();
	var memberClassesWalked = 0;

	/** Whether `memberNotes` started from the last build's program (`seedMemberNotes`), so kept code is not read again. */
	var memberNotesSeeded = false;

	/** The classes whose specializations keep only the members their program reaches. */
	var demandDeclarations = SpecializationMembers.DemandDeclarations.NONE;

	/** What the last build kept for this one (`RetainedFromPrevious`); null in a build that keeps nothing. */
	var retained:Null<RetainedFromPrevious> = null;

	/** Previous build's cached owner specialization lookup, for per-method reuse when only some methods were invalidated. */
	var previousSpecialization:Null<(name:String) -> Null<RetainedFromPrevious.OwnerSpecialization>> = null;

	/** Artifacts invalidated in this build, used to guard per-method reuse of partially invalidated owner specializations. */
	var invalidatedUnits:Null<Map<String, Bool>> = null;

	/** The program being typed, which has the current declaration of a class whose bodies alone changed (`ownerDeclaration`). */
	var typedProgram:Null<SemanticProgram> = null;

	/** Reusable empty `TypingOutput` for owner specialization methods that produce no helpers, closures, or type requests. */
	var scratchOwnerMethodUnit:Null<TypingOutput> = null;

	/**
	 * Whether this build types any declared body. One that types none reaches nothing new: what the code it keeps and
	 * generates again reaches was typed when that code was first made, so `typeReachedBodies` has nothing to look for.
	 */
	var typesBodies = false;

	/** `TypingRequest.leavesReachedBodies`. */
	public var leavesReachedBodies = false;

	/** `TypingRequest.emitsDescriptors`. */
	public var emitsDescriptors = true;

	/** Whether this build keeps the last one's declarations (`keptTyped`), from which the generators make their functions. */
	var declarationsKept = false;

	/**
	 * What the bodies failed with, once they are typed, when the program is whole without them (`TypingSession.standIn`): the rest of
	 * the typing goes on, for an editor's analysis to keep, and whatever it meets, the program fails with this.
	 */
	var bodyFailure:Null<TypingFailure> = null;

	public function new(bodyTyper:BodyTyper, reverseTypingOrder:Bool = false,
			?nullSafety:Array<compiler.NullSafetyRule>, lambdaTrailingValues:Bool = false, everyMember:Bool = false) {
		this.bodyTyper = bodyTyper;
		this.everyMember = everyMember;
		bodyTyper.session.recordsLambdaTrailingValues = lambdaTrailingValues;
		if (nullSafety != null)
			bodyTyper.session.nullSafety.rules = nullSafety;
		this.reverseTypingOrder = reverseTypingOrder;
		var session = bodyTyper.session;
		this.session = session;
		// A generic extern's native takes and gives its type parameters erased (`CallResolver.genericNativeCall`).
		this.externTyper = new ExternTyper(fn -> BodyTyper.functionTypeParameters(fn).length == 0
			? bodyTyper.argumentTypesOf(fn) : bodyTyper.argumentTypesOf(fn, DynamicMethods.eraseParameters(fn, [])),
			fn -> BodyTyper.functionTypeParameters(fn).length == 0 ? bodyTyper.lowerType(fn.result,
			fn.span) : session.representation.semanticType(fn.result, fn.span, DynamicMethods.eraseParameters(fn,
			[])));
		this.assembler = new TypedProgramAssembler(session);
	}

	static final NON_VALUE_FACTS:StructProperties.StructPropertyFacts = {
		flat: false,
		portable: false,
		native: false,
		flatPath: "",
		portablePath: ""
	};

	@:processWide("empty method list, never mutated")
	static final NO_METHODS:Array<AstFunction> = [];

	/**
	 * Whether a build that keeps the typed declarations of some modules (`unkeptSources`) makes the natives and the checks of each
	 * declaration again for every module: after a declaration changed, the kept modules' are not known to hold.
	 */
	public var setupAgain = false;

	/** Previous build's declared classes, by name, for reusing unchanged field initializers when no declarations are kept. */
	var previousClasses:Null<Map<String, TypedClass>> = null;

	static function sameRefreshed(planned:Map<String, Bool>, found:Map<String, Bool>):Bool {
		for (name in planned.keys())
			if (!found.exists(name))
				return false;
		for (name in found.keys())
			if (!planned.exists(name))
				return false;
		return true;
	}

	/**
	 * The program's native type descriptors, which `WarmLineage` keeps while no declaration they are made from is replaced; `check`
	 * (`--check-reuse`) makes them again and compares.
	 */
	function describeNativeTypes(semantic:SemanticProgram,
			check:Bool):Array<compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData> {
		var known = semantic.warm.descriptors;
		if (known != null && known.emitted == emitsDescriptors && !check)
			return known.descriptors;
		var requested = session.representation.genericOwnerRequestCount(),
			descriptors = bodyTyper.expressionTyper.nativeTypeDescriptors(emitsDescriptors);
		if (check && known != null && known.emitted == emitsDescriptors) {
			var same = known.descriptors.length == descriptors.length;
			if (same)
				for (index in 0...descriptors.length)
					if (known.descriptors[index].name != descriptors[index].name
						|| known.descriptors[index].hash != descriptors[index].hash) {
						same = false;
						break;
					}
			if (!same)
				throw new InternalError("--check-reuse: the kept native type descriptors are not those the declarations give");
		}
		// Describing a type that asked for a specialization asks for it again in every build.
		if (session.representation.genericOwnerRequestCount() == requested)
			semantic.warm.descriptors = {emitted: emitsDescriptors, descriptors: descriptors};
		return descriptors;
	}

	/**
	 * Types the program. A body (a function, a field initializer) whose typing fails is recorded and left out, and the other bodies are
	 * typed; the program then fails with every recorded error, before anything is generated from the bodies. An error outside the
	 * bodies (a declaration, a generated helper) stops typing where it is met, with the errors recorded before it.
	 */
	public function typeProgramMeasured(semantic:SemanticProgram, selected:Null<Map<String, Bool>>, requireMain:Bool,
			entryPoint:Null<String>,
			?keptTyped:compiler.types.TypedDeclarations, ?facts:compiler.semantic.ProgramFacts,
			?retained:RetainedFromPrevious, ?kept:KeptDeclarations,
			?entrySpan:SourceSpan, ?defaults:Array<SelectedDefault>,
			keepCheckedBodies:Bool = false, ?unkeptSources:Map<String, Bool>,
			?nativeOrder:Array<String>, ?lazySlots:LazyDeclarationSlots,
			?previousSpecialization:(name:String) -> Null<RetainedFromPrevious.OwnerSpecialization>,
			?invalidated:Map<String, Bool>, ?repairedSyntax:Array<Diagnostic>,
			unitLintFacts:Bool = false):MeasuredTypedProgram {
		session.keepsCheckedBodies = keepCheckedBodies;
		session.recordsUnitLintFacts = unitLintFacts;
		if (repairedSyntax != null)
			session.recordRepairedSyntax(repairedSyntax);
		// The editor indexes what a failed body's statements that type give too.
		// A kept program's failed bodies answer the editor's later queries as far as they type.
		session.keepsPartialBodies = keepCheckedBodies || session.keepsFailedBodies;
		this.previousSpecialization = previousSpecialization;
		this.invalidatedUnits = invalidated;
		this.typedProgram = semantic;
		this.scratchOwnerMethodUnit = null;
		try {
			var typed = typeProgramPhases(semantic, selected, requireMain, entryPoint, keptTyped, facts, retained,
				kept, entrySpan, defaults ?? [], unkeptSources, nativeOrder, lazySlots);
			if (!session.standsIn())
				session.failIfRecovered([]);
			return typed;
		} catch (caught:CompileError) {
			var bodies = bodyFailure, error = caught;
			// As if typing had stopped once the bodies were typed.
			if (bodies != null) {
				session.indexPartialBodies(bodies);
				bodyFailure = null;
				error = bodies;
			}
			previousClasses = null;
			this.previousSpecialization = null;
			this.invalidatedUnits = null;
			// The declarations the table belongs to are shared with the programs kept before, which would keep it.
			var types = session.types;
			if (types != null)
				types.endTyping();
			// A failure after the bodies were typed carries them already; any other comes with the errors recovered before it.
			if (error is TypingFailure)
				throw error;
			throw session.withRecovered(error);
		}
	}

	function typeProgramPhases(semantic:SemanticProgram, selected:Null<Map<String, Bool>>, requireMain:Bool,
			entryPoint:Null<String>, keptTyped:Null<compiler.types.TypedDeclarations>,
			facts:Null<compiler.semantic.ProgramFacts>,
			retained:Null<RetainedFromPrevious>, kept:Null<KeptDeclarations>,
			entrySpan:Null<SourceSpan>,
			defaults:Array<SelectedDefault>, unkeptSources:Null<Map<String, Bool>> = null,
			nativeOrder:Null<Array<String>> = null, ?lazySlots:LazyDeclarationSlots):MeasuredTypedProgram {
		var allocationAtStart = AllocationMeter.sample();
		var startedAt = Clock.unixTime() * 1000.0;
		semantic.lifecycle.requireAtLeast(SignatureTyped);
		selectedBodies = selected;
		keptFunction = kept == null ? null : kept.keptFunction;
		checkedBody = kept?.checkedBody;
		var declaresFunction = kept == null ? null : kept.declares;
		keptSpecializationMethods.clear();
		memberNotes.clear();
		demandOwners.clear();
		memberWalked = 0;
		memberWalkedGenerated.clear();
		memberClassesWalked = 0;
		if (everyMember) {
			demandDeclarations = SpecializationMembers.DemandDeclarations.NONE;
		} else {
			var cachedDecls = semantic.demandDeclarations;
			if (cachedDecls == null) {
				cachedDecls = new SpecializationMembers.DemandDeclarations(semantic.program.classes);
				semantic.demandDeclarations = cachedDecls;
			}
			demandDeclarations = cachedDecls;
		}
		this.retained = retained;
		typesBodies = selected != null && !Maps.isEmpty(selected);
		declarationsKept = keptTyped != null;
		// A class typed again as a declaration keeps the initializers of the fields that are as they were, from the kept classes.
		previousClasses = setupAgain && keptTyped != null && unkeptSources != null && selected != null
			? [for (cached in keptTyped.classes) if (cached.specializationOrigin == null) cached.name => cached]
			: ProgramTyperReuse.indexPreviousClasses(keptTyped, retained, selected);
		session.keptHelpers = retained == null ? null : retained.helpers;
		assembler.bindKeptUses(kept == null ? null : kept.typeUses, kept == null ? null : kept.keepTypeUses,
			kept != null && kept.check);
		session.bindSemantic(semantic, bodyTyper.defaultValueType, this, kept == null ? null : kept.moduleKeys,
			kept != null && kept.check);
		if (kept != null && selected != null)
			requiredTypes().seedFunctions(kept.signature, selected, kept.check);
		if (previousClasses != null && selected != null)
			ProgramTyperReuse.seedUnchangedFields(semantic.program.classes, previousClasses, selected, requiredTypes());
		// The declarations the selected functions are members of, found once: `selected` stays as it is until the bodies are typed.
		var selectedOwners = selected == null ? null : ProgramTyperReuse.selectedOwners(selected);
		// Only a program refreshed from an earlier build's asks which declarations the selected functions are members of.
		var refreshing:Map<String, Bool> = [],
			cachedClassDeclarations:Array<Null<AstClass>> = [],
			owners:Map<String, Bool> = (selectedOwners != null
				&& (keptTyped != null || semantic.replacedEnums != null)) ? selectedOwners : [];
		// Where the last typing of these classes left their headers, only the replaced and the selected ones are looked at.
		var headers:Null<TypedClassHeaders> = null,
			refreshPlan:Null<TypedClassHeaders.ClassRefreshPlan> = null;
		var keepsHeaders = keptTyped != null && unkeptSources == null && !semantic.isLazy;
		if (keptTyped != null && keepsHeaders) {
			var known = semantic.warm.typedHeaders;
			if (known != null && known.typed == keptTyped.classes) {
				headers = known;
				refreshPlan = known.plan(semantic.program.classes, selected, owners, semantic.warm.staleClasses);
			}
		}
		if (keptTyped != null && headers != null && refreshPlan != null && !(kept != null && kept.check)) {
			headers.bindNativeLayouts(session);
			headers.seedFieldTypes(semantic.program.classes, refreshPlan, requiredTypes());
			refreshing = refreshPlan.refreshing;
		} else if (keptTyped != null) {
			ProgramTyperReuse.bindCachedNativeLayouts(session, keptTyped.classes);
			cachedClassDeclarations = ProgramTyperReuse.cachedDeclarations(semantic.program.classes, keptTyped.classes,
				isExternClass);
			refreshing = ProgramTyperReuse.classesToRefresh(cachedClassDeclarations, keptTyped.classes, selected,
				owners, requiredTypes(), unkeptSources);
			if (refreshPlan != null && !sameRefreshed(refreshPlan.refreshing, refreshing))
				throw new InternalError("--check-reuse: the class headers refresh other classes than the whole program does");
			// A full look finds them for the next build, and typed every replaced class whose file differs.
			if (keepsHeaders && headers == null)
				headers = TypedClassHeaders.of(semantic.program.classes, keptTyped.classes, cachedClassDeclarations);
			refreshPlan = null;
		}
		var program = semantic.program;
		var lazyKept = keptTyped != null && semantic.isLazy;
		var keptAllDeclarations = keptTyped != null && unkeptSources == null && !(kept != null && kept.check);
		var partialKept = keptTyped != null && unkeptSources != null;
		var partialIndex:Null<ProgramTyperReuse.PartialKeptIndex> = keptTyped != null && unkeptSources != null
			? new ProgramTyperReuse.PartialKeptIndex(keptTyped, unkeptSources, !semantic.isLazy) : null;
		// Whether the natives and the checks of each declaration are kept with the declarations, or made again for every module.
		var keptSetup = partialKept && !setupAgain;
		// An enum abstract value may call a class's static, as a constant that is not one does before it is rejected.
		session.bindNominalDeclarations();
		if (lazyKept) {
			for (decl in program.abstracts) {
				var values = decl.values;
				if (values != null) {
					RawEnumGenerator.validate(session, bodyTyper, decl);
					FlagsGenerator.validate(session, bodyTyper, decl);
					for (value in values)
						EnumAbstractValues.raw(bodyTyper, decl, value);
				}
			}
		} else if (!keptAllDeclarations) {
			for (decl in session.declarations.enumAbstractsInOrder()) {
				if (keptSetup && partialIndex != null && !partialIndex.isUnkeptSpan(decl.span))
					continue;
				RawEnumGenerator.validate(session, bodyTyper, decl);
				FlagsGenerator.validate(session, bodyTyper, decl);
				var values = decl.values;
				if (values != null)
					for (value in values)
						EnumAbstractValues.raw(bodyTyper, decl, value);
			}
		}
		// With the facts of `SemanticAssembly` there is nothing to infer: they are about this same program. They are known before
		// anything reads a field's type, which can type its initializer (`DeclarationTypeTable`).
		if (facts == null) {
			bodyTyper.declareNoReturnFunctions();
			session.inferPureFunctions();
		} else {
			bodyTyper.useNoReturnFunctions(facts.noReturn);
			session.usePureFunctions(facts.pure, facts.inference, kept != null && kept.check);
		}
		ProgramDeclarationValidator.validateEnums(session, program.enums, semantic.replacedEnums, owners,
			kept != null && kept.check);
		for (decl in program.abstracts)
			if (decl.units != null && decl.units.length > 0
				&& !(keptSetup && partialIndex != null && !partialIndex.isUnkeptSpan(decl.span)))
				AbstractUnits.validate(session, bodyTyper, decl);
		bodyTyper.expressionTyper.prepareNativeTypeAnnotations(program, semantic);
		var typedNatives:Array<TypedNative> = keptTyped == null || (partialKept && setupAgain) ? [] : keptTyped.natives;
		var copiedNatives = keptTyped == null || (partialKept && setupAgain);
		inline function pushNative(native:TypedNative):Void {
			if (!copiedNatives) {
				typedNatives = typedNatives.copy();
				copiedNatives = true;
			}
			typedNatives.push(native);
		}
		var keptNativeCount = typedNatives.length;
		assembler.registerAliasTypes(program.aliases, typedNatives, bodyTyper.lowerType);
		if (keptTyped == null || partialKept)
			for (fn in program.functions) {
				var missingExtern = keptSetup && partialIndex != null && fn.isExtern == true
					&& !StdlibNames.isIntrinsic(fn.name) && !partialIndex.hasKeptNative(fn.name, fn.span);
				if (keptSetup && partialIndex != null && !partialIndex.isUnkeptSpan(fn.span) && !missingExtern)
					continue;
				if (session.externals.exists(fn.name))
					BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
						'Function "${fn.name}" conflicts with a registered native', fn.span);
				ProgramDeclarationValidator.checkOverloads(fn, null);
				if (fn.isExtern == true && !StdlibNames.isIntrinsic(fn.name)
					&& (!keptSetup || partialIndex == null || !partialIndex.hasKeptNative(fn.name, fn.span)))
					pushNative(externTyper.typeExtern(fn));
			}
		if (keptTyped == null || partialKept)
			for (classDecl in program.classes) {
				var defaultLibrary = externTyper.nativeLibrary(classDecl.name, classDecl.metadata),
					externClass = classDecl.isExtern == true || defaultLibrary != null;
				if (keptSetup && partialIndex != null) {
					var needsSetup = externClass ? partialIndex.isUnkeptSpan(classDecl.span)
						: partialIndex.needsClass(classDecl.name, classDecl.span);
					if (!needsSetup) {
						var missingExternMethod = false;
						for (method in classDecl.methods)
							if ((!externClass && method.isExtern == true
								&& ProgramDeclarationValidator.isIntrinsic(classDecl, method)))
								continue;
							else if (externClass || method.isExtern == true) {
								var nativeName = method.name.contains(".")
									? method.name : classDecl.name + "." + method.name;
								if (!partialIndex.hasKeptNative(nativeName, classDecl.span)) {
									missingExternMethod = true;
									break;
								}
							}
						if (!missingExternMethod)
							continue;
					}
				}
				ProgramDeclarationValidator.requireIntrinsics(classDecl);
				for (method in classDecl.methods)
					ProgramDeclarationValidator.checkOverloads(method, classDecl);
				// An extern class's methods are natives, and so is an `extern` method without a body in any other class,
				// except an intrinsic: the compiler expands each call, so there is no native to bind.
				for (method in classDecl.methods)
					if (!externClass && method.isExtern == true
						&& ProgramDeclarationValidator.isIntrinsic(classDecl, method))
						continue;
					else if (externClass || method.isExtern == true) {
						if (!method.isStatic)
							BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
								'Extern instance method "${classDecl.name}.${method.name}" is not supported yet',
								method.span);
						var nativeName = method.name.contains(".")
							? method.name : classDecl.name + "." + method.name;
						if (!keptSetup || partialIndex == null
							|| !partialIndex.hasKeptNative(nativeName, classDecl.span))
							pushNative(externTyper.typeExtern(method, nativeName, null, defaultLibrary, null,
								defaultLibrary != null));
					}
			}
		if (keptTyped == null || partialKept)
			for (abstractDecl in program.abstracts) {
				if (keptSetup && partialIndex != null && !partialIndex.isUnkeptSpan(abstractDecl.span)) {
					var missingExternMethod = false;
					for (method in abstractDecl.methods)
						if (abstractDecl.isExtern == true || method.isExtern == true) {
							var nativeName = method.name.contains(".")
								? method.name : abstractDecl.name + "." + method.name;
							if (!partialIndex.hasKeptNative(nativeName, abstractDecl.span)) {
								missingExternMethod = true;
								break;
							}
						}
					if (!missingExternMethod)
						continue;
				}
				var defaultLibrary = abstractDecl.isExtern == true ? externTyper.nativeLibrary(abstractDecl.name,
					abstractDecl.metadata) : null;
				for (method in abstractDecl.methods)
					if (abstractDecl.isExtern == true || method.isExtern == true) {
						var nativeName = method.name.contains(".")
							? method.name : abstractDecl.name + "." + method.name;
						if (keptSetup && partialIndex != null
							&& partialIndex.hasKeptNative(nativeName, abstractDecl.span))
							continue;
						var receiverType = (method.isStatic
							|| method.name == "new") ? null : session.declarations.resolve(abstractDecl.underlying,
							abstractDecl.span,
							BodyTyper.declarationTypeSubstitutions(abstractDecl.name, abstractDecl.typeParameters));
						var resultOverride = method.name == "new"
							? session.declarations.resolve(abstractDecl.underlying, abstractDecl.span,
							BodyTyper.declarationTypeSubstitutions(abstractDecl.name, abstractDecl.typeParameters))
							: null;
						pushNative(externTyper.typeExtern(method, nativeName, receiverType, defaultLibrary,
							resultOverride));
					}
			}
		var addedNatives = keptSetup && typedNatives.length > keptNativeCount
			? typedNatives.slice(keptNativeCount) : [];
		if (keptSetup && nativeOrder != null && nativeOrder.length > 0 && typedNatives.length > keptNativeCount)
			typedNatives = ProgramTyperReuse.orderNatives(typedNatives, nativeOrder);
		if (keptTyped == null || partialKept) {
			// A C native binding replaces a function's body, so only an extern function can carry one; on any other function the
			// body would silently run instead of the native. (`@:hlNative` with a body binds the native, as in Haxe.)
			for (fn in program.functions)
				if ((!keptSetup || partialIndex == null || partialIndex.isUnkeptSpan(fn.span)) && fn.isExtern != true)
					ProgramDeclarationValidator.rejectNativeBinding(fn, fn.name);
			for (classDecl in program.classes)
				if ((!keptSetup || partialIndex == null || partialIndex.needsClass(classDecl.name, classDecl.span))
					&& classDecl.isExtern != true
					&& externTyper.nativeLibrary(classDecl.name, classDecl.metadata) == null)
					for (method in classDecl.methods)
						if (method.isExtern != true)
							ProgramDeclarationValidator.rejectNativeBinding(method, classDecl.name + "." + method.name);
			for (abstractDecl in program.abstracts)
				if ((!keptSetup || partialIndex == null || partialIndex.isUnkeptSpan(abstractDecl.span))
					&& abstractDecl.isExtern != true)
					for (method in abstractDecl.methods)
						if (method.isExtern != true)
							ProgramDeclarationValidator.rejectNativeBinding(method,
								abstractDecl.name + "." + method.name);
			for (abstractDecl in program.abstracts)
				if (!keptSetup || partialIndex == null || partialIndex.isUnkeptSpan(abstractDecl.span))
					AbstractProperties.validate(session, abstractDecl);
			for (interfaceDecl in program.interfaces)
				if (!keptSetup || partialIndex == null
					|| partialIndex.needsInterface(interfaceDecl.name, interfaceDecl.span))
					InterfaceProperties.validate(interfaceDecl);
			for (classDecl in program.classes)
				if ((!keptSetup || partialIndex == null || partialIndex.needsClass(classDecl.name, classDecl.span))
					&& classDecl.isExtern != true)
					ClassProperties.validate(session, classDecl);
		}
		for (native in typedNatives)
			switch native.convention {
				case CNative(_, _):
					session.cNativeFunctions.set(native.name, true);
				case HashLinkNative:
			}
		var setupDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterSetup = AllocationMeter.sample();
		if (!lazyKept && (keptTyped == null || partialKept || (kept != null && kept.check))) {
			bodyTyper.checkNoReturnOverrides();
			bodyTyper.checkNoGcOverrides();
		}
		var noReturnDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterNoReturn = AllocationMeter.sample();
		// Body typing reads native layouts, and an unannotated declaration's body is typed as soon as its type is first needed.
		if (keptTyped == null)
			ProgramNativeLayouts.prepareNativeLayouts(session, externTyper, program.classes);
		else if (partialKept && partialIndex != null) {
			var unkeptNativeClasses = [
				for (c in program.classes)
					if (partialIndex.needsClass(c.name, c.span)) c
			];
			if (unkeptNativeClasses.length > 0)
				ProgramNativeLayouts.prepareNativeLayouts(session, externTyper, unkeptNativeClasses, keptTyped.classes);
		}
		if (requireMain && !(lazyKept && entryPoint != null && selected != null && !selected.exists(entryPoint)))
			ProgramDeclarationValidator.validateEntryPoint(session, bodyTyper, entryPoint, entrySpan);
		function typeEnumDecl(enumDecl:compiler.syntax.Ast.AstEnum):TypedEnum
			return session.typeDeclaration(enumDecl.name, enumDecl.span.file.origin.path, NO_METHODS, () -> {
				session.declarations.checkEnum(enumDecl);
				return ({
					name: enumDecl.name,
					isRecursive: session.enumRepresentations.isRecursive(enumDecl.name),
					equatable: DeclaredConformance.has(session,
						TInstance(NominalKind.Enum, DeclarationId.of(enumDecl.name), []),
						StdlibNames.EQUATABLE),
					hashable: DeclaredConformance.has(session,
						TInstance(NominalKind.Enum, DeclarationId.of(enumDecl.name), []),
						StdlibNames.HASHABLE),
					metadata: enumDecl.metadata,
					cases: [for (caseDecl in enumDecl.cases)
						{
							name: caseDecl.name,
							metadata: caseDecl.metadata,
							params: [
								for (param in caseDecl.params)
									session.representation.enumStorageType(enumDecl.typeParameters, param,
									TInstance(NominalKind.Enum, DeclarationId.of(enumDecl.name), []))
							],
							span: caseDecl.span
						}],
					span: enumDecl.span
				}:TypedEnum);
			});
		function typeInterfaceDecl(interfaceDecl:compiler.syntax.Ast.AstInterface):TypedInterface
			return session.typeDeclaration(interfaceDecl.name, interfaceDecl.span.file.origin.path,
				interfaceDecl.methods, () -> {
					session.declarations.checkInterface(interfaceDecl);
					return ({
						name: interfaceDecl.name,
						bases: [
							for (base in interfaceDecl.bases)
								if (!StructProperties.isConstraintSyntax(base)
								&& session.interfaceDecls.exists(BodyTyper.inheritanceName(base)))
								BodyTyper.inheritanceName(base)
						],
						methods: [for (method in interfaceDecl.methods) if (method.isDynamic != true)
							{
								name: method.name,
								arguments: [
									for (argument in method.arguments)
										session.representation.resolveMethodArgument(TInstance(NominalKind.Interface,
										DeclarationId.of(interfaceDecl.name),
										[for (_ in interfaceDecl.typeParameters) TDynamic]),
										interfaceDecl.name, argument)
										.physical
								],
								result: erasureType(interfaceDecl, method.result, method.span)
							}]
					}:TypedInterface);
				});
		var lazyPartial = partialKept && semantic.isLazy;
		var unkeptInterfaces:Array<TypedInterface> = [];
		var typedEnums = ProgramTyperReuse.mergeEnums(program.enums, keptTyped, partialKept, lazyPartial,
			partialIndex, lazySlots, typeEnumDecl),
			typedInterfaces = ProgramTyperReuse.mergeInterfaces(program.interfaces, keptTyped, partialKept,
				lazyPartial, partialIndex, lazySlots, unkeptInterfaces, typeInterfaceDecl),
			deferredBaseOwners:Array<AstClass> = [],
			typedClasses:Array<TypedClass> = keptTyped == null
				? typeDeclaredClasses(program.classes, selected)
				: headers != null && refreshPlan != null
				? headers.refresh(semantic.program.classes, selected, refreshPlan,
				decl -> ProgramOwnerSpecializer.requestBaseOwner(session, decl,
				session.representation.erasedNominalSubstitutions(decl.name)),
				(decl, sel) -> typeClass(decl, sel))
				: partialIndex == null ? ProgramTyperReuse.refreshCachedClasses(cachedClassDeclarations,
				keptTyped.classes,
				selected, refreshing,
				decl -> ProgramOwnerSpecializer.requestBaseOwner(session, decl,
				session.representation.erasedNominalSubstitutions(decl.name)),
				(decl, sel) -> typeClass(decl, sel))
				: lazyPartial ? ProgramTyperReuse.refreshLazyPartialCachedClasses(session, program.classes,
				keptTyped.classes, selected, refreshing, owners, partialIndex, lazySlots, isExternClass,
				(decl, sel) -> typeClass(decl, sel))
				: ProgramTyperReuse.refreshPartialCachedClasses(program.classes, keptTyped.classes, selected,
				refreshing,
				partialIndex, deferredBaseOwners, isExternClass, (decl, sel) -> typeClass(decl, sel, setupAgain)),
			typedFunctions:Array<TypedFunction> = [];
		// Unchanged code keeps the generic owners and generated classes it uses, whether or not the declaration metadata of the
		// previous program is reused. Owners are asked for again and typed from the current declarations, so a program that
		// gained or changed declarations still has every owner its unchanged callers refer to. With reused metadata the
		// generated classes are already among the cached ones.
		var carriedSpecializations:Null<Map<String, TypedClass>> = lazyPartial ? [] : null;
		var carriedEnumSpecializations:Null<Map<String, Bool>> = lazyPartial ? [] : null;
		var carryClasses = keptTyped == null || partialKept;
		if (retained != null) {
			var carried = ProgramTyperReuse.takeFromPrevious(session, retained, carryClasses,
				keptSpecializationMethods, carriedSpecializations, carriedEnumSpecializations, typedEnums);
			if (carryClasses)
				typedClasses = typedClasses.concat(carried);
		}
		for (declaration in deferredBaseOwners)
			ProgramOwnerSpecializer.requestBaseOwner(session, declaration,
				session.representation.erasedNominalSubstitutions(declaration.name));
		var lastUnitNotes = kept == null ? null : kept.memberDemands;
		memberNotesSeeded = lastUnitNotes != null;
		if (lastUnitNotes != null)
			ProgramOwnerSpecializer.seedMemberNotes(this, lastUnitNotes, selected, carriedSpecializations,
				kept == null || kept.check ? null : kept.memberNoteSummary);
		else if (kept != null && kept.forEachKeptFunction != null)
			ProgramOwnerSpecializer.seedRestoredMemberNotes(this, kept.forEachKeptFunction, selected,
				carriedSpecializations);
		if (keptTyped != null && !partialKept)
			typedClasses = headers != null ? headers.withoutSpecializations(typedClasses)
				: [for (cached in typedClasses) if (cached.specializationOrigin == null) cached];
		if (keptTyped == null || partialKept) {
			ProgramDeclarationValidator.validateTypedEnumMemoryTypes(session, typedEnums, partialKept, partialIndex);
			ProgramDeclarationValidator.validateTypedInterfaceMemoryTypes(program.interfaces, typedInterfaces,
				partialKept, lazyPartial, partialIndex);
		}
		if (keptTyped == null)
			typedClasses = ProgramNativeLayouts.layoutNativeClasses(session, typedClasses);
		else if (partialKept) {
			var hasUnkeptNative = false;
			for (cls in typedClasses)
				if ((cls.isNativeValue || cls.isFlat) && cls.nativeLayouts.length == 0) {
					hasUnkeptNative = true;
					break;
				}
			if (hasUnkeptNative)
				typedClasses = ProgramNativeLayouts.layoutNativeClasses(session, typedClasses);
			else
				ProgramTyperReuse.bindCachedNativeLayouts(session, typedClasses);
		}
		if (kept != null && kept.discardTypedBodies == true) {
			var meta = compiler.types.analysis.ParallelSafetyChecker.metadataOf(semantic.program);
			semantic.parallelSafetyMetadata = meta;
			assembler.discardBodies = Maps.isEmpty(meta.parallelParams);
		}
		var metadataDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterMetadata = AllocationMeter.sample();
		// Each body is a unit typed into its own output; the outputs are merged in declaration order once all are typed.
		// Reversed, the three groups of bodies are typed last first as well as each group's bodies.
		var moduleFunctions:Array<TypedFunction> = [],
			abstractFunctions:Array<TypedFunction> = [],
			classUnits:Array<TypingOutput> = [],
			functionUnits:Array<TypingOutput> = [],
			abstractUnits:Array<TypingOutput> = [];
		if (reverseTypingOrder) {
			abstractFunctions = ProgramBodyTyping.typeAbstractFunctions(this, program.abstracts, selected,
				selectedOwners, abstractUnits);
			moduleFunctions = ProgramBodyTyping.typeModuleFunctions(this, program.functions, selected, functionUnits);
		}
		// After a declaration changed, the classes typed again had their bodies left for now, as a build that keeps no declaration
		// leaves them: every declaration's errors come before any body's.
		if (keptTyped == null || (partialKept && setupAgain && !lazyPartial))
			typedClasses = ProgramBodyTyping.typeClassBodies(this, program, typedClasses, selected, classUnits);
		var classBodiesDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterClassBodies = AllocationMeter.sample();
		if (!reverseTypingOrder) {
			moduleFunctions = ProgramBodyTyping.typeModuleFunctions(this, program.functions, selected, functionUnits);
			abstractFunctions = ProgramBodyTyping.typeAbstractFunctions(this, program.abstracts, selected,
				selectedOwners, abstractUnits);
		}
		ProgramBodyTyping.checkNativeBoundBodies(this, program, selected, selectedOwners);
		ProgramBodyTyping.checkEnumMethods(this, program.enums, selected, selectedOwners);
		ProgramBodyTyping.checkDefaults(this, defaults);
		var mergedUnits = classUnits.concat(functionUnits).concat(abstractUnits);
		session.mergeUnits(mergedUnits);
		bodyTyper.genericInstantiation.rebuildRequested();
		classUnits.truncate(0);
		functionUnits.truncate(0);
		abstractUnits.truncate(0);
		mergedUnits.truncate(0);
		for (fn in moduleFunctions)
			typedFunctions.push(fn);
		if (selected == null) {
			for (classDecl in typedClasses)
				for (method in classDecl.methods)
					typedFunctions.push(method);
		} else if (headers != null && selectedOwners != null) {
			for (index in headers.ownedIndices(selectedOwners, typedClasses)) {
				var classDecl = typedClasses[index];
				if (selectedOwners.exists(classDecl.name))
					for (method in classDecl.methods)
						if (selected.exists(method.name))
							typedFunctions.push(method);
			}
		} else {
			for (classDecl in typedClasses)
				if (selectedOwners != null && selectedOwners.exists(classDecl.name))
					for (method in classDecl.methods)
						if (selected.exists(method.name))
							typedFunctions.push(method);
		}
		for (fn in abstractFunctions)
			typedFunctions.push(fn);
		// What the bodies ask for is generated next: not from a program some of whose bodies failed. The ones that typed go with
		// the failure, with the lambdas and specializations they made and the bodies checked for the editor.
		if (session.recoveredErrors.length > 0) {
			var conversion = session.programOutput.closureConversion,
				typed = [for (fn in typedFunctions) if (!session.standIns.exists(fn.name)) fn].concat([
					for (index in 0...conversion.generatedFunctionCount())
						conversion.generatedFunction(index)
				]);
			if (!session.standsIn())
				session.failIfRecovered(typed);
			bodyFailure = session.recoveredFailure(typed);
			session.recoveredErrors.truncate(0);
		}
		var functionBodiesDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterFunctionBodies = AllocationMeter.sample();
		// Field and signature types can request owners without a construction expression. A
		// generated owner's fields and methods can request further owners, so drain to a fixed point.
		// On a lazy body-only restart (ADR 0025, F5.3c), unchanged kept declarations already have their
		// structures, enum specializations, and generic owners carried from the store: registering them
		// again would lazily materialize every type argument module across the entire program.
		var usedSummary = false;
		var usedSummaryBase:Null<TypedProgramAssembler.KeptRegistrationSummary> = null;
		var summaryReflectedIndices:Null<Array<Int>> = null;
		var dirtySummaryClasses:Null<Array<Int>> = null;
		var summaryBaseCount = 0;
		var fallbackOrigin = typedFunctions.length > 0 ? typedFunctions[0].name : null;
		var canTrackSummary = !lazyPartial && kept != null && !kept.check && kept.keepRegistrationSummary != null;
		var trackBaseClassCount = typedClasses.length;
		var trackBaseEnums = typedEnums.copy();
		var unkeptLazyClasses:Null<Array<TypedClass>> = null;
		if (lazyPartial && partialIndex != null) {
			var unkeptTypedClasses = [
				for (classDecl in typedClasses)
					if (classDecl.specializationOrigin == null
					&& (partialIndex.needsClass(classDecl.name, classDecl.span) || refreshing.exists(classDecl.name)
					|| (selected != null && owners.exists(classDecl.name))))
					classDecl
			];
			unkeptLazyClasses = unkeptTypedClasses;
			var unkeptTypedEnums = [
				for (enumDecl in typedEnums)
					if (enumDecl.specializationOrigin == null && partialIndex.needsEnum(enumDecl.name, enumDecl.span))
					enumDecl
			];
			assembler.registerProgramTypes(typedFunctions, unkeptTypedClasses, unkeptInterfaces,
				unkeptTypedEnums, addedNatives);
		} else {
			var summary = kept == null || kept.check ? null : kept.registrationSummary;
			if (summary != null && keptTyped != null && !lazyPartial
				&& summary.classes.length == typedClasses.length
				&& summary.interfaces.length == typedInterfaces.length
				&& summary.natives.length == typedNatives.length
				&& summary.enums.length == typedEnums.length) {
				var allOk = true;
				if (summary.interfaces != typedInterfaces)
					for (i in 0...typedInterfaces.length)
						if (summary.interfaces[i] != typedInterfaces[i]) {
							allOk = false;
							break;
						}
				if (allOk && summary.natives != typedNatives)
					for (i in 0...typedNatives.length)
						if (summary.natives[i] != typedNatives[i]) {
							allOk = false;
							break;
						}
				if (allOk)
					for (i in 0...typedEnums.length)
						if (summary.enums[i] != typedEnums[i]) {
							allOk = false;
							break;
						}
				var dirty:Array<Int> = [];
				if (allOk)
					for (i in 0...typedClasses.length)
						if (typedClasses[i] != summary.classes[i]) {
							dirty.push(i);
							if (dirty.length > 64) {
								allOk = false;
								break;
							}
						}
				if (allOk) {
					usedSummary = true;
					usedSummaryBase = summary;
					summaryReflectedIndices = summary.reflectedClassIndices;
					dirtySummaryClasses = dirty;
					summaryBaseCount = typedClasses.length;
					for (fn in typedFunctions)
						assembler.registerFunction(fn);
					var aIdx = 0, dIdx = 0;
					var active = summary.activeClassIndices;
					while (aIdx < active.length || dIdx < dirty.length) {
						var idx:Int;
						if (dIdx >= dirty.length || (aIdx < active.length && active[aIdx] < dirty[dIdx])) {
							idx = active[aIdx++];
						} else if (aIdx >= active.length || dirty[dIdx] < active[aIdx]) {
							idx = dirty[dIdx++];
						} else {
							idx = active[aIdx++];
							dIdx++;
						}
						assembler.registerClass(typedClasses[idx], fallbackOrigin, idx);
					}
					for (idx in summary.activeInterfaceIndices)
						assembler.registerInterface(typedInterfaces[idx], idx);
					for (idx in summary.activeEnumIndices)
						assembler.registerEnum(typedEnums[idx], idx);
					assembler.registerNatives(typedNatives);
				}
			}
			if (!usedSummary) {
				if (canTrackSummary)
					assembler.beginRegistrationTracking();
				assembler.registerProgramTypes(typedFunctions, typedClasses, typedInterfaces, typedEnums, typedNatives);
				if (canTrackSummary)
					assembler.endRegistrationTracking();
			}
		}
		if (retained != null && invalidatedUnits != null && Maps.isEmpty(invalidatedUnits))
			session.programOutput.restoreOwnerOrder(retained.declarations);
		var ownerSpecializations:Array<RetainedFromPrevious.OwnerSpecialization> = [],
			previousAliases = retained == null ? null
				: TypeRepresentation.aliasesByOwner(retained.declarations.genericOwnerAliases,
				retained.releasedAliases),
			ownerIndex = 0,
			generatedIndex = 0,
			pathClassIndex = 0,
			enumIndex = 0;
		var keyPaths = new KeyPathRuntime(session, typedClasses),
			ownerBatch:Null<OwnerBatch> = null;
		function drainRuntimeTypes():Void
			while (true) {
				while (enumIndex < session.enumRepresentations.count()) {
					var carriedEnums = carriedEnumSpecializations;
					var enumName = carriedEnums == null ? null
						: EnumRuntimeType.name(session.programOutput.enumType(enumIndex));
					if (enumName != null && carriedEnums != null && carriedEnums.exists(enumName)) {
						enumIndex++;
						continue;
					}
					var declaration = session.enumRepresentations.declaration(enumIndex++);
					typedEnums.push(declaration);
					assembler.registerEnum(declaration);
				}
				var pathHelpers = keyPaths.drain();
				for (helper in pathHelpers) {
					typedFunctions.push(helper);
					assembler.registerFunction(helper);
				}
				while (pathClassIndex < keyPaths.newClasses.length) {
					var cache = keyPaths.newClasses[pathClassIndex++];
					typedClasses.push(cache);
					assembler.registerClass(cache);
				}
				while (generatedIndex < session.programOutput.closureConversion.generatedFunctionCount()) {
					var made = [for (index in generatedIndex...session.programOutput.closureConversion
						.generatedFunctionCount())
						session.programOutput.closureConversion.generatedFunction(index)];
					generatedIndex += made.length;
					for (fn in made)
						typedFunctions.push(fn);
					assembler.registerFunctions(made);
				}
				if (enumIndex < session.enumRepresentations.count())
					continue;
				if (ownerIndex >= session.representation.genericOwnerRequestCount())
					break;
				var request = session.representation.genericOwnerRequest(ownerIndex++);
				var carriedSpecs = carriedSpecializations;
				if (carriedSpecs != null && carriedSpecs.exists(request.name))
					continue;
				var declaration = ProgramOwnerSpecializer.ownerDeclaration(this, request.origin);
				if (declaration == null)
					throw new InternalError('Missing generic owner declaration "${request.origin}"');
				final ownerDecl:AstClass = declaration;
				var kept = ProgramTyperReuse.keptSpecialization(retained, request),
					onDemand = ProgramOwnerSpecializer.demandsMembers(this, ownerDecl);
				// A specialization kept with a member the program no longer asks for is completed again, without it.
				if (kept != null && onDemand) {
					ProgramOwnerSpecializer.readMemberNotes(this, typedClasses, typedFunctions, [], new SymbolMap(),
						memberNotesSeeded);
					if (!ProgramOwnerSpecializer.hasOnlyWanted(this, ownerDecl, request.name, kept.typed))
						kept = null;
				}
				var keptOutput = kept == null ? null : kept.output,
					keepsSpecialization = false,
					methodUses:Null<Array<Null<ProgramTypeUses>>> = null,
					specialization:RetainedFromPrevious.OwnerSpecialization;
				var aliases = previousAliases;
				if (kept != null && keptOutput != null && aliases != null) {
					keepsSpecialization = true;
					session.keepOwnerSpecialization(kept, aliases);
					specialization = kept;
					for (method in kept.typed.methods)
						keptSpecializationMethods.set(method.name, true);
				} else {
					// A kept owner restored without its substitutions is typed again when it no longer keeps (`withSubstitutions`).
					request = session.representation.withSubstitutions(request);
					var batch = ownerBatch;
					if (retained == null && (batch == null || !batch.holds(ownerIndex - 1))) {
						batch = OwnerBatch.typed(this, ownerIndex - 1);
						ownerBatch = batch;
					}
					var made = batch == null ? null : batch.merge(ownerIndex - 1);
					if (made != null) {
						specialization = made;
						methodUses = batch == null ? null : batch.mergedUses;
					} else {
						var previousSpec = previousSpecialization == null ? null : previousSpecialization(request.name);
						specialization = session.typeOwnerSpecializationParts(request.name, ownerDecl,
							() -> ProgramOwnerSpecializer.completeOwner(this, ownerDecl, request, previousSpec,
							aliases),
							onDemand ? member -> SpecializationMembers.waits(ownerDecl,
							member.utf8Bytes().drop(request.name.byteLength() + 1)) : null);
					}
				}
				var specialized = specialization.typed;
				typedClasses.push(specialized);
				for (method in specialized.methods)
					typedFunctions.push(method);
				var demandOwner:Null<DemandOwner> = null;
				if (onDemand) {
					var members = new SymbolMap<Bool>();
					for (method in specialized.methods)
						members.set(SymbolTable.intern(method.name.utf8Bytes().drop(request.name.byteLength() + 1)),
							true);
					demandOwner = {
						declaration: ownerDecl,
						request: request,
						members: members,
						index: typedClasses.length - 1,
						record: -1
					};
					demandOwners.set(SymbolTable.intern(request.name), demandOwner);
				}
				// A kept specialization is registered as the build that typed it registered it, and is kept as it is.
				var registration = assembler.registerSpecialization(specialized, specialization.registration,
					methodUses);
				if (specialization.output != null) {
					ownerSpecializations.push(keepsSpecialization ? specialization : {
						typed: specialized,
						output: specialization.output,
						methodOutputs: specialization.methodOutputs,
						registration: registration
					});
					if (demandOwner != null)
						demandOwner.record = ownerSpecializations.length - 1;
				}
			}
		drainRuntimeTypes();
		// Reflection can expose a field as Dynamic without a source-level enum conversion.
		var reflectedClassIndex = lazyPartial ? typedClasses.length : usedSummary ? summaryBaseCount : 0,
			reflectedEnums = new SymbolMap<Bool>(),
			trackedReflectedIndices:Null<Array<Int>> = !usedSummary && canTrackSummary ? [] : null;
		function replayReflected(entries:Array<ProgramTypeUses.ReflectedEnumUse>):Void
			for (entry in entries) {
				if (entry.bareEnumId >= 0) {
					var symbol = compiler.core.Symbol.SymbolId.fromInt(entry.bareEnumId);
					if (reflectedEnums.exists(symbol))
						continue;
					reflectedEnums.set(symbol, true);
				}
				EnumEqualityGenerator.requestReflective(session, entry.type, entry.span);
				if (DeclaredConformance.hasId(session, entry.type, DeclarationId.EQUATABLE))
					EnumEqualityGenerator.request(session, entry.type, entry.span);
			}
		function dedupeReflected(collected:Array<ProgramTypeUses.ReflectedEnumUse>):Array<ProgramTypeUses.ReflectedEnumUse> {
			if (collected.length <= 1)
				return collected;
			var seen = new SymbolMap<Bool>(), unique:Array<ProgramTypeUses.ReflectedEnumUse> = [];
			for (entry in collected) {
				var sym = SymbolTable.intern(entry.reflectiveName);
				if (!seen.exists(sym)) {
					seen.set(sym, true);
					unique.push(entry);
				}
			}
			return unique;
		}
		function requestFieldReflection(classDecl:TypedClass):Void {
			var uses = assembler.settledClassUses(classDecl.name, classDecl.fields);
			if (uses != null) {
				if (!uses.hasReflectedEnums)
					return;
				var cached = uses.cachedReflected;
				if (uses.cachedReflectedReady) {
					if (cached != null)
						replayReflected(cached);
					return;
				}
				var collected:Array<ProgramTypeUses.ReflectedEnumUse> = [];
				for (field in classDecl.fields)
					EnumDynamicBox.requestReflectedTypes(session, field.type, field.span, null,
						reflectedEnums, collected);
				uses.setCachedReflected(dedupeReflected(collected));
				return;
			}
			for (field in classDecl.fields)
				EnumDynamicBox.requestReflectedTypes(session, field.type, field.span, null,
					reflectedEnums);
		}
		// Lazy restarts skip registering kept declarations, but their field and native types still expose enums.
		var keptEnums:Null<Map<String, TypedEnum>> = lazyPartial ? [for (decl in typedEnums) decl.name => decl] : null;
		if (lazyPartial && partialIndex != null) {
			for (classDecl in typedClasses)
				if (classDecl.specializationOrigin == null
					&& partialIndex.needsClass(classDecl.name, classDecl.span))
					requestFieldReflection(classDecl);
				else
					for (field in classDecl.fields)
						EnumDynamicBox.requestReflectedTypes(session, field.type, field.span, null, reflectedEnums,
							null, keptEnums);
		} else if (usedSummary && summaryReflectedIndices != null) {
			var rIdx = 0, dIdx = 0, dirty = dirtySummaryClasses ?? [];
			while (rIdx < summaryReflectedIndices.length || dIdx < dirty.length) {
				var idx:Int;
				if (dIdx >= dirty.length
					|| (rIdx < summaryReflectedIndices.length && summaryReflectedIndices[rIdx] < dirty[dIdx])) {
					idx = summaryReflectedIndices[rIdx++];
				} else if (rIdx >= summaryReflectedIndices.length || dirty[dIdx] < summaryReflectedIndices[rIdx]) {
					idx = dirty[dIdx++];
				} else {
					idx = summaryReflectedIndices[rIdx++];
					dIdx++;
				}
				requestFieldReflection(typedClasses[idx]);
			}
			var keepSummary = kept == null ? null : kept.keepRegistrationSummary;
			if (canTrackSummary && keepSummary != null && usedSummaryBase != null && dirty.length > 0) {
				var baseSummary = usedSummaryBase;
				var updatedClasses = baseSummary.classes.copy();
				var extraActive:Array<Int> = [], extraReflected:Array<Int> = [];
				for (idx in dirty) {
					var cls = typedClasses[idx];
					updatedClasses[idx] = cls;
					var uses = assembler.settledClassUses(cls.name, cls.fields);
					if ((cls.isValue && !cls.isNativeValue) || uses == null || !uses.isEmpty())
						extraActive.push(idx);
					if (uses == null || uses.hasReflectedEnums)
						extraReflected.push(idx);
				}
				inline function mergeSorted(left:Array<Int>, right:Array<Int>):Array<Int> {
					if (right.length == 0)
						return left;
					var out:Array<Int> = [], i = 0, j = 0;
					while (i < left.length || j < right.length) {
						if (j >= right.length || (i < left.length && left[i] < right[j]))
							out.push(left[i++]);
						else if (i >= left.length || right[j] < left[i])
							out.push(right[j++]);
						else {
							out.push(left[i++]);
							j++;
						}
					}
					return out;
				}
				keepSummary({
					classes: updatedClasses,
					interfaces: baseSummary.interfaces,
					enums: baseSummary.enums,
					natives: baseSummary.natives,
					activeClassIndices: mergeSorted(baseSummary.activeClassIndices, extraActive),
					activeInterfaceIndices: baseSummary.activeInterfaceIndices,
					activeEnumIndices: baseSummary.activeEnumIndices,
					reflectedClassIndices: mergeSorted(baseSummary.reflectedClassIndices, extraReflected)
				});
			}
		} else if (trackedReflectedIndices != null) {
			while (reflectedClassIndex < trackBaseClassCount) {
				var idx = reflectedClassIndex++;
				var classDecl = typedClasses[idx];
				var uses = assembler.settledClassUses(classDecl.name, classDecl.fields);
				if (uses == null || uses.hasReflectedEnums)
					trackedReflectedIndices.push(idx);
				requestFieldReflection(classDecl);
			}
			var keepSummary = kept == null ? null : kept.keepRegistrationSummary,
				activeClasses = assembler.activeClassIndices,
				activeInterfaces = assembler.activeInterfaceIndices,
				activeEnums = assembler.activeEnumIndices,
				reflectedIndices:Array<Int> = trackedReflectedIndices;
			if (keepSummary != null && activeClasses != null && activeInterfaces != null && activeEnums != null) {
				var classIndices:Array<Int> = activeClasses,
					interfaceIndices:Array<Int> = activeInterfaces,
					enumIndices:Array<Int> = activeEnums;
				keepSummary({
					classes: typedClasses.slice(0, trackBaseClassCount),
					interfaces: typedInterfaces,
					enums: trackBaseEnums,
					natives: typedNatives,
					activeClassIndices: classIndices,
					activeInterfaceIndices: interfaceIndices,
					activeEnumIndices: enumIndices,
					reflectedClassIndices: reflectedIndices
				});
			}
		}
		function reflectNewClasses():Void {
			while (reflectedClassIndex < typedClasses.length)
				requestFieldReflection(typedClasses[reflectedClassIndex++]);
		}
		// Keep the concrete enum operations available for those raw runtime descriptors.
		// Native signatures can expose a typed enum (including a container element) as Dynamic.
		if (typedFunctions.length > 0) {
			var owner = typedFunctions[0];
			var nativesUses = lazyPartial ? null : assembler.settledNativesUses(typedNatives);
			if (nativesUses != null) {
				if (nativesUses.hasReflectedEnums) {
					var cached = nativesUses.cachedReflected;
					if (nativesUses.cachedReflectedReady) {
						if (cached != null)
							replayReflected(cached);
					} else {
						var collected:Array<ProgramTypeUses.ReflectedEnumUse> = [];
						for (native in typedNatives) {
							for (argument in native.arguments)
								EnumDynamicBox.requestReflectedTypes(session, argument, owner.span, null,
									reflectedEnums, collected);
							EnumDynamicBox.requestReflectedTypes(session, native.result, owner.span, null,
								reflectedEnums, collected);
						}
						nativesUses.setCachedReflected(dedupeReflected(collected));
					}
				}
			} else {
				for (native in typedNatives) {
					for (argument in native.arguments)
						EnumDynamicBox.requestReflectedTypes(session, argument, owner.span, null,
							reflectedEnums, null, keptEnums);
					EnumDynamicBox.requestReflectedTypes(session, native.result, owner.span, null,
						reflectedEnums, null, keptEnums);
				}
			}
		}
		// Generated bodies can request owners, closures, paths and further helpers. Complete
		// them together; a helper is not finished merely because its own request map is stable.
		var equalities:Map<String, TypedFunction> = [],
			enumTexts:Map<String, TypedFunction> = [],
			classCreators:Map<String, TypedFunction> = [],
			typeInfos:Map<String, TypedFunction> = [],
			hashes:Map<String, TypedFunction> = [],
			compares:Map<String, TypedFunction> = [],
			enumMethods:Map<String, TypedFunction> = [],
			enumAdapters = new SymbolMap<TypedClass>(),
			codecs:Map<String, TypedFunction> = [],
			rawMethods:Map<String, TypedFunction> = [],
			flagMethods:Map<String, TypedFunction> = [];
		if (lazyPartial && unkeptLazyClasses != null)
			retainLazyValueEqualities(typedClasses, typedInterfaces, unkeptLazyClasses, fallbackOrigin, equalities);
		function requestCount():Int
			return session.programOutput.requests.count() + session.keyPaths.definitions.size()
				+ session.representation.genericOwnerRequestCount()
				+ session.programOutput.closureConversion.generatedFunctionCount()
				+ session.enumRepresentations.count();
		var reached = new ReachedBodies(program, declaresFunction, session.classDecls, kept?.followRestored);
		function generatedNow():Array<Map<String, TypedFunction>>
			return [
				flagMethods,
				rawMethods,
				codecs,
				hashes,
				compares,
				equalities,
				classCreators,
				enumTexts,
				typeInfos,
				enumMethods
			];
		/** Takes what the kept bodies reached since name of the last build's generated types, as `takeFromPrevious` did for the others. */
		function takeReached():Void {
			var takenSince = retained?.takenSince, more = takenSince == null ? null : takenSince();
			if (retained == null || more == null)
				return;
			for (carried in ProgramTyperReuse.takeFromPrevious(session, {
				declarations: retained.declarations,
				classes: more.classes,
				enums: more.enums,
				helpers: retained.helpers,
				specializations: retained.specializations,
				releasedAliases: retained.releasedAliases
			}, carryClasses, keptSpecializationMethods, carriedSpecializations, carriedEnumSpecializations, typedEnums))
				{
				typedClasses.push(carried);
				assembler.registerClass(carried);
			}
		}
		while (true) {
			drainRuntimeTypes();
			reflectNewClasses();
			ProgramBodyTyping.typeReachedBodies(this, reached, program, typedClasses, typedFunctions, generatedNow(),
				enumAdapters);
			takeReached();
			drainRuntimeTypes();
			while (ProgramOwnerSpecializer.typeDemandedMembers(this, typedClasses, typedFunctions, generatedNow(),
				enumAdapters, ownerSpecializations))
				drainRuntimeTypes();
			var before = requestCount();
			for (method in FlagsGenerator.generate(session, bodyTyper, flagMethods))
				assembler.registerFunction(method);
			for (method in RawEnumGenerator.generate(session, bodyTyper, rawMethods))
				assembler.registerFunction(method);
			for (codec in WireCodecGenerator.generate(session, typedClasses, typedEnums, codecs))
				assembler.registerFunction(codec);
			for (codec in WireCodecGenerator.generateJson(session, typedClasses, typedEnums, codecs))
				assembler.registerFunction(codec);
			for (codec in WireCodecGenerator.generatePlainJson(session, typedClasses, typedEnums, codecs))
				assembler.registerFunction(codec);
			for (codec in WireCodecGenerator.generateToml(session, typedClasses, typedEnums, codecs))
				assembler.registerFunction(codec);
			for (schema in JsonSchemaGenerator.generate(session, bodyTyper, typedClasses, typedEnums, codecs))
				assembler.registerFunction(schema);
			for (adapter in EnumInterfaceAdapter.generate(session)) {
				enumAdapters.set(SymbolTable.intern(adapter.name), adapter);
				requestFieldReflection(adapter);
				for (method in adapter.methods)
					assembler.registerFunction(method);
				assembler.registerClass(adapter, adapter.methods.length > 0 ? adapter.methods[0].name : null);
			}
			for (hash in HashGenerator.generate(session)) {
				hashes.set(hash.name, hash);
				assembler.registerFunction(hash);
			}
			for (compare in CompareGenerator.generate(session)) {
				compares.set(compare.name, compare);
				assembler.registerFunction(compare);
			}
			for (equality in ValueEqualityGenerator.generate(session, bodyTyper)) {
				equalities.set(equality.name, equality);
				assembler.registerFunction(equality);
			}
			for (equality in EnumEqualityGenerator.generate(session, bodyTyper)) {
				equalities.set(equality.name, equality);
				assembler.registerFunction(equality);
			}
			for (creator in TypeReflection.generate(session, bodyTyper)) {
				classCreators.set(creator.name, creator);
				assembler.registerFunction(creator);
			}
			for (text in EnumTextGenerator.generate(session)) {
				enumTexts.set(text.name, text);
				assembler.registerFunction(text);
			}
			for (info in TypeInfoGenerator.generate(session, bodyTyper, typeInfos)) {
				typeInfos.set(info.name, info);
				assembler.registerFunction(info);
			}
			for (method in EnumConformanceMethods.generate(session, bodyTyper)) {
				enumMethods.set(method.name, method);
				assembler.registerFunction(method);
			}
			drainRuntimeTypes();
			reflectNewClasses();
			if (before == requestCount()
				&& (selectedBodies == null || !typesBodies || leavesReachedBodies
				|| !reached.pending(typedFunctions, generatedNow(), enumAdapters))
				&& !ProgramOwnerSpecializer.membersPending(this, typedClasses, typedFunctions, generatedNow(),
				enumAdapters))
				break;
		}
		function appendSorted(generated:Map<String, TypedFunction>):Void {
			if (compiler.core.Maps.isEmpty(generated))
				return;
			var names = [for (name in generated.keys()) name];
			std.Comparison.sort(names);
			for (name in names) {
				var fn = generated.get(name);
				if (fn != null)
					typedFunctions.push(fn);
			}
		}
		appendSorted(flagMethods);
		appendSorted(rawMethods);
		appendSorted(codecs);
		if (!enumAdapters.isEmpty()) {
			var adapterNames = [for (sym in enumAdapters.keys()) sym.name()];
			std.Comparison.sort(adapterNames);
			// An adapter the code typed again asked for again replaces the one carried from the previous program
			// (`ProgramTyperReuse.takeFromPrevious`), so the program lists it once, where a fresh build lists it.
			var position = typedClasses.length;
			while (position-- > 0) {
				var classSym = SymbolTable.known(typedClasses[position].name);
				if (!classSym.isNone() && enumAdapters.exists(classSym))
					typedClasses.splice(position, 1);
			}
			for (name in adapterNames) {
				var adapter = enumAdapters.get(SymbolTable.intern(name));
				if (adapter != null) {
					typedClasses.push(adapter);
					for (method in adapter.methods)
						typedFunctions.push(method);
				}
			}
		}
		appendSorted(enumMethods);
		appendSorted(hashes);
		appendSorted(compares);
		appendSorted(equalities);
		appendSorted(classCreators);
		appendSorted(enumTexts);
		appendSorted(typeInfos);
		var nativeTypeDescriptors = semantic.isLazy ? [] : describeNativeTypes(semantic, kept != null && kept.check);
		var generatedDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterGenerated = AllocationMeter.sample();
		// Every call is typed, so an abstract's member no code called is checked alone; its lint facts join the program's.
		var checkedBodies = session.takeCheckedBodies();
		semantic.lifecycle.advanceAll(BodyTyped);
		var bodyTransitionDoneAt = Clock.unixTime() * 1000.0;
		var result:TypedProgram = assembler.assemble(typedEnums, typedInterfaces, typedClasses, typedFunctions,
			typedNatives, nativeTypeDescriptors);
		compiler.types.analysis.ParallelSafetyChecker.checkSemantic(semantic, result,
			kept == null ? null : kept.parallelCache);
		var assemblyDoneAt = Clock.unixTime() * 1000.0;
		var allocationAfterAssembly = AllocationMeter.sample();
		if (headers != null) {
			semantic.warm.typedHeaders = headers.forTyped(result.classes);
			var plan = refreshPlan;
			semantic.warm.staleClasses = plan == null ? [] : plan.stale;
		} else {
			semantic.warm.typedHeaders = null;
			semantic.warm.staleClasses = [];
		}
		semantic.lifecycle.advanceAll(Finalized);
		var finalizationDoneAt = Clock.unixTime() * 1000.0;
		var typedRuntimeDependencies = assembler.runtimeDependencies();
		var allocationAfterFinalize = AllocationMeter.sample();
		var inferredSignatures = requiredTypes().typedSignatures();
		var failure:Null<TypingFailure> = null;
		if (session.standsIn()) {
			// Errors met once the bodies had failed are of what is made for them, which the program does not come to.
			failure = session.recoveredFailure([]);
			if (bodyFailure != null && failure != null)
				throw failure;
			failure = bodyFailure ?? failure;
			if (failure != null) {
				for (body in failure.checkedBodies)
					checkedBodies.push(body);
				session.indexPartialBodies(failure);
			}
		}
		requiredTypes().endTyping();
		previousClasses = null;
		return {
			failure: failure,
			program: result,
			runtimeDependencies: typedRuntimeDependencies,
			typedUnits: session.programOutput.records.typedUnits,
			anonymousUnits: session.programOutput.records.orderedAnonymousUnits(),
			ownerSpecializations: ownerSpecializations,
			inferredSignatures: inferredSignatures,
			checkedBodies: checkedBodies,
			openedStructures: session.programOutput.records.openedStructuresByUnit(),
			enumSpecializations: session.programOutput.records.enumSpecializationsByUnit(),
			lintUnits: session.recordsUnitLintFacts ? session.programOutput.records.lintFacts().byUnit() : [],
			metrics: {
				allocationPhases: [
					AllocationMeter.delta("typer-setup", allocationAtStart, allocationAfterSetup),
					AllocationMeter.delta("typer-no-return", allocationAfterSetup, allocationAfterNoReturn),
					AllocationMeter.delta("typer-metadata", allocationAfterNoReturn, allocationAfterMetadata),
					AllocationMeter.delta("typer-class-bodies", allocationAfterMetadata, allocationAfterClassBodies),
					AllocationMeter.delta("typer-function-bodies", allocationAfterClassBodies,
						allocationAfterFunctionBodies),
					AllocationMeter.delta("typer-generated", allocationAfterFunctionBodies, allocationAfterGenerated),
					AllocationMeter.delta("typer-assembly", allocationAfterGenerated, allocationAfterAssembly),
					AllocationMeter.delta("typer-finalize", allocationAfterAssembly, allocationAfterFinalize)
				],
				declarationMs: semantic.lifecycleMetrics.declarationMs,
				shapeConnectionMs: semantic.lifecycleMetrics.shapeConnectionMs,
				signatureTypingMs: semantic.lifecycleMetrics.signatureTypingMs,
				setupMs: setupDoneAt - startedAt,
				noReturnMs: noReturnDoneAt - setupDoneAt,
				metadataMs: metadataDoneAt - noReturnDoneAt,
				classBodiesMs: classBodiesDoneAt - metadataDoneAt,
				functionBodiesMs: functionBodiesDoneAt - classBodiesDoneAt,
				generatedMs: generatedDoneAt - functionBodiesDoneAt,
				bodyTransitionMs: bodyTransitionDoneAt - generatedDoneAt,
				assemblyMs: assemblyDoneAt - bodyTransitionDoneAt,
				finalizationMs: finalizationDoneAt - assemblyDoneAt
			}
		};
	}

	/**
	 * On a lazy body-only restart (ADR 0025, F5.3c), kept classes are skipped by `registerProgramTypes` so their
	 * type-argument modules stay unparsed. Kept `Equatable` structs still need their value-equality providers in the
	 * program whenever a body edit introduces a `Dynamic` equality (`IrValueDynamicDispatch`), or `ProgramUnits` would
	 * prune them. Carry each kept struct's helper directly from `session.keptHelper` without touching `classDecls`, and
	 * request generation only when no kept helper is available.
	 */
	function retainLazyValueEqualities(typedClasses:Array<TypedClass>, typedInterfaces:Array<TypedInterface>,
			unkeptTypedClasses:Array<TypedClass>, fallbackOrigin:Null<String>,
			equalities:Map<String, TypedFunction>):Void {
		var unkeptSet:Map<String, Bool> = [for (decl in unkeptTypedClasses) decl.name => true];
		var ifaceBases:Map<String, Array<String>> = [for (iface in typedInterfaces) iface.name => iface.bases];
		var equatableCache:Map<String, Bool> = [
			StdlibNames.EQUATABLE => true,
			StdlibNames.HASHABLE => true,
			StdlibNames.COMPARABLE => true
		];
		function isEquatableInterface(name:String, visiting:Map<String, Bool>):Bool {
			var known = equatableCache.get(name);
			if (known != null)
				return known;
			if (visiting.exists(name))
				return false;
			visiting.set(name, true);
			var bases = ifaceBases.get(name);
			var conforms = false;
			if (bases != null)
				for (base in bases)
					if (isEquatableInterface(base, visiting)) {
						conforms = true;
						break;
					}
			equatableCache.set(name, conforms);
			return conforms;
		}
		for (classDecl in typedClasses) {
			if (!classDecl.isValue || classDecl.isNativeValue || unkeptSet.exists(classDecl.name))
				continue;
			var origin = classDecl.methods.length > 0 ? classDecl.methods[0].name : fallbackOrigin;
			if (origin == null)
				continue;
			var conforms = false;
			for (iface in classDecl.interfaces)
				if (isEquatableInterface(iface, [])) {
					conforms = true;
					break;
				}
			if (!conforms)
				continue;
			var genericParameters = classDecl.genericParameters;
			var type = TInstance(NominalKind.Class,
				DeclarationId.of(classDecl.specializationOrigin ?? classDecl.name),
				classDecl.specializationArguments
				?? (genericParameters == null ? [] : [for (_ in genericParameters) TDynamic]));
			if (session.representation.containsTypeParameter(type, []))
				continue;
			var helperName = session.helperNames.named(ValueEqualityGenerator.PREFIX, type);
			var keptEq = session.keptHelper(helperName, classDecl.span);
			if (keptEq != null)
				equalities.set(keptEq.name, keptEq);
			else
				ValueEqualityGenerator.request(session, type, classDecl.span);
		}
	}

	function isExternClass(declaration:AstClass):Bool
		return declaration.isExtern == true
			|| externTyper.nativeLibrary(declaration.name, declaration.metadata) != null;

	function requiredTypes():DeclarationTypeTable {
		var types = session.types;
		if (types == null)
			throw new InternalError("Field initializers are typed after the program is bound");
		return types;
	}

	function createClassBodyWorker():ProgramTyper {
		var workerSession = session.workerClone(),
			workerBodyTyper = BodyTyper.fromSession(workerSession);
		workerBodyTyper.expressionTyper.shareAnnotationValues(bodyTyper.expressionTyper);
		workerSession.bindWorkerTypes(requiredTypes(), workerBodyTyper.defaultValueType);
		var workerTyper = new ProgramTyper(workerBodyTyper, false, null, session.recordsLambdaTrailingValues);
		workerTyper.requiredTypes().bindTyping(workerTyper);
		return workerTyper;
	}

	/** A worker for `OwnerBatch`: it reads this typer's member notes, which no one writes meanwhile. */
	function createOwnerWorker():ProgramTyper {
		var worker = createClassBodyWorker();
		worker.assembler.discardBodies = assembler.discardBodies;
		worker.memberNotes = memberNotes;
		worker.demandDeclarations = demandDeclarations;
		return worker;
	}

	function erasureType(declaration:compiler.syntax.Ast.AstInterface, type:compiler.syntax.Ast.AstType,
			span:SourceSpan):CompilerType {
		return session.representation.physicalType(type, span,
			session.representation.erasedNominalSubstitutions(declaration.name));
	}

	/**
	 * The declared classes with their fields and initializers typed and their method bodies deferred, in declaration order.
	 * Each field initializer is a unit (`UnitKind.Initializer`), and so is the rest of each class; their outputs are merged into the
	 * program's once all are typed, each class's initializers first.
	 */
	function typeDeclaredClasses(declarations:Array<AstClass>, selected:Null<Map<String, Bool>>):Array<TypedClass> {
		var typed:Array<Null<TypedClass>> = [for (_ in declarations) null],
			units:Array<Array<TypingOutput>> = [for (_ in declarations) []];
		for (index in ProgramBodyTyping.typingOrder(this, declarations.length)) {
			var classDecl = declarations[index];
			if (classDecl.isExtern != true && externTyper.nativeLibrary(classDecl.name, classDecl.metadata) == null) {
				var unit = session.beginUnit(), fieldUnits:Array<TypingOutput> = [];
				typed[index] = typeClass(classDecl, selected, true, null, fieldUnits);
				session.endUnit(unit);
				fieldUnits.push(unit);
				units[index] = fieldUnits;
			}
		}
		session.mergeUnits([for (classUnits in units) for (unit in classUnits) unit]);
		return [for (typedClass in typed) if (typedClass != null) typedClass];
	}

	/**
	 * Types `classDecl`: its fields, their initializers and its method signatures, and its method bodies unless they are deferred. A
	 * declared class's field initializers are units of their own, whose outputs are added to `fieldUnits` in declaration order, or
	 * merged into the program's at once without it. A specialization is typed without its initializers and method bodies: its shape,
	 * which `typeOwnerShape` makes when the owner is requested and `completeOwner` completes.
	 */
	function typeClass(classDecl:AstClass, selected:Null<Map<String, Bool>>, deferMethodBodies:Bool = false,
			?specialization:compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation,
			?fieldUnits:Array<TypingOutput>):TypedClass {
		if (specialization == null && fieldUnits == null) {
			var units:Array<TypingOutput> = [], typed = typeClass(classDecl, selected, deferMethodBodies, null, units);
			session.mergeUnits(units);
			return typed;
		}
		if (specialization != null)
			return typeClassDeclaration(classDecl, selected, deferMethodBodies, specialization, fieldUnits);
		// The declaration's record is of the declaration alone: its methods' bodies are units of their own, typed after it.
		var typed = session.typeDeclaration(classDecl.name, classDecl.span.file.origin.path, classDecl.methods, () -> {
			// A record of a declaration always has what its checks read: analysis made them under this unit, or they are made here.
			session.declarations.checkClass(classDecl);
			readInherited(classDecl);
			return typeClassDeclaration(classDecl, selected, true, null, fieldUnits);
		});
		if (deferMethodBodies)
			return typed;
		var bodies = ProgramBodyTyping.typeSingleClassBody(this, classDecl, typed, selected, fieldUnits ?? []);
		return bodies == null ? typed : {
			name: typed.name,
			genericParameters: typed.genericParameters,
			isValue: typed.isValue,
			isFlat: typed.isFlat,
			isPortable: typed.isPortable,
			isNativeValue: typed.isNativeValue,
			isNullSafe: typed.isNullSafe,
			nativeLayouts: typed.nativeLayouts,
			base: typed.base,
			erasedStorage: typed.erasedStorage,
			interfaces: typed.interfaces,
			fields: typed.fields,
			methods: bodies,
			span: typed.span
		};
	}

	/**
	 * Records that the declaration being typed read every base and interface of `classDecl`, and theirs: what it inherits,
	 * overrides and implements, which its checks compare it with, is all of each.
	 */
	function readInherited(classDecl:AstClass):Void {
		var pending:Array<String> = [], seen:Map<String, Bool> = [];
		var base = classDecl.base;
		if (base != null)
			pending.push(BodyTyper.inheritanceName(base));
		for (implemented in classDecl.interfaces)
			pending.push(BodyTyper.inheritanceName(implemented));
		while (pending.length > 0) {
			var name = pending.pop();
			if (name == null || seen.exists(name))
				continue;
			seen.set(name, true);
			session.readDeclaration(name);
			if (session.classDecls.exists(name)) {
				var parent = session.classDecls.get(name), above = parent.base;
				if (above != null)
					pending.push(BodyTyper.inheritanceName(above));
				for (implemented in parent.interfaces)
					pending.push(BodyTyper.inheritanceName(implemented));
			} else if (session.interfaceDecls.exists(name))
				for (extended in session.interfaceDecls.get(name).bases)
					if (!StructProperties.isConstraintSyntax(extended))
						pending.push(BodyTyper.inheritanceName(extended));
		}
	}

	function typeClassDeclaration(classDecl:AstClass, selected:Null<Map<String, Bool>>, deferMethodBodies:Bool,
			specialization:Null<compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation>,
			fieldUnits:Null<Array<TypingOutput>>):TypedClass {
		var isStruct = classDecl.isStruct == true,
			requestedValue = isStruct || ProgramDeclarationValidator.hasMetadata(classDecl.metadata, "value"),
			isNativeValue = ProgramDeclarationValidator.validateRepresentationMetadata(classDecl.metadata,
				requestedValue),
			isValue = requestedValue && !isNativeValue;
		ProgramDeclarationValidator.validateStructPropertyMetadata(classDecl, isValue, isNativeValue);
		// Reject value capabilities on reference declarations before typing their fields or initializers.
		if (!isStruct && (classDecl.interfaces.length > 0 || classDecl.base != null)) {
			var actual = TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), [
				for (parameter in classDecl.typeParameters)
					TTypeParameter(DeclarationId.of(classDecl.name), parameter)
			]);
			for (capability in [StdlibNames.COMPARABLE, StdlibNames.HASHABLE, StdlibNames.EQUATABLE])
				if (session.relations.isAssignable(actual,
					TInstance(NominalKind.Interface, DeclarationId.of(capability), [])))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Class "${classDecl.name}" cannot conform to ${StdlibNames.displayName(capability)}; use a struct for value equality',
						classDecl.span);
		}

		if (isStruct)
			for (declared in classDecl.interfaces)
				DeclaredConformance.rejectReference(session, "Struct", classDecl.name,
					session.declarations.resolve(declared, classDecl.span,
					BodyTyper.declarationTypeSubstitutions(classDecl.name, classDecl.typeParameters)), classDecl.span);
		if (isStruct && isNativeValue)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Struct "${classDecl.name}" does not use @:repr; native layout is inferred from its fields',
				classDecl.span);
		if (isValue)
			ProgramDeclarationValidator.validateFiniteValueLayout(session, classDecl, [], new SymbolMap());
		if ((isValue || isNativeValue) && classDecl.base != null)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Value class "${classDecl.name}" cannot extend another class', classDecl.span);
		if (((isValue && !isStruct) || isNativeValue) && classDecl.interfaces.length > 0)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Value class "${classDecl.name}" cannot implement interfaces', classDecl.span);
		if (isNativeValue && classDecl.typeParameters.length > 0)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Native value record "${classDecl.name}" cannot be generic',
				classDecl.span);
		if (isNativeValue) {
			for (field in classDecl.fields) {
				if (field.isStatic)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'Native value record "${classDecl.name}" cannot declare static fields',
						field.span);
				if (field.initializer != null)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'Native value field "${classDecl.name}.${field.name}" cannot have an initializer', field.span);
			}
			for (method in classDecl.methods)
				if (!method.isStatic)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'Native value record "${classDecl.name}" cannot declare instance methods or constructors',
						method.span);
		}
		var fields:Array<TypedField> = [],
			fieldNames = new SymbolMap<Bool>(),
			previousClass = (specialization == null
				&& previousClasses != null) ? previousClasses.get(classDecl.name) : null,
			erasedSubstitutions = specialization == null
				? session.representation.erasedNominalSubstitutions(classDecl.name) : specialization.substitutions;
		for (field in classDecl.fields) {
			if (specialization != null && field.isStatic)
				continue;
			var fieldSym = SymbolTable.intern(field.name);
			if (fieldNames.exists(fieldSym))
				BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT, 'Duplicate field "${classDecl.name}.${field.name}"',
					field.span);
			if (field.isInline && !field.isStatic)
				BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Inline field "${classDecl.name}.${field.name}" must be static', field.span);
			if (field.isInline && field.initializer == null)
				BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'Inline field "${classDecl.name}.${field.name}" requires an initializer',
					field.span);
			var type = session.declarations.types.fieldType(classDecl.name, field, erasedSubstitutions);
			if ((switch (type) {
				case TVoid: true;
				default: false;
			}))
				BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				'Field "${classDecl.name}.${field.name}" cannot have type Void', field.span);
			if (!requestedValue && !isNativeValue && NativeLayout.containsNativeMemoryOnlyType(type))
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'C types and native records can only appear in value structs or native value record fields',
					field.span);
			// A borrowed view may hold another, being no longer lived than what it is made from. A specialization is made for
			// code that names it, which is where a view as its type argument is an error.
			if (specialization == null
				&& (compiler.types.analysis.BorrowedViews.has(classDecl.metadata) && !field.isStatic
				? session.borrowedViews.holdsView(type) : session.borrowedViews.mentionsView(type)))
				compiler.types.analysis.BorrowedViews.fail(type, 'is stored in field "${classDecl.name}.${field.name}"',
					field.span);
			var initializer:Null<TypedBody> = null,
				initializerContextWarnings:Null<Array<Diagnostic>> = null,
				inlineValue:Null<compiler.types.TypedAst.TypedExpression> = null,
				parsedInitializer = field.initializer;
			var reusedField:Null<TypedField> = null;
			if (parsedInitializer != null && specialization == null) {
				if (field.isInline) {
					var resolved = bodyTyper.resolveInlineConstant(classDecl.name, field.name, field.span);
					if (resolved == null)
						BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
							'Unable to resolve inline constant "${classDecl.name}.${field.name}"',
							field.span);
					else {
						initializer = resolved.initializer;
						inlineValue = resolved.value;
					}
				} else {
					reusedField = ProgramTyperReuse.findReusableField(previousClass, classDecl.name, field, type,
						selected);
					if (reusedField != null) {
						initializer = reusedField.initializer;
						initializerContextWarnings = reusedField.warnings;
					} else {
						// A declared class's initializer is a unit of its own, typed here or earlier, when its type was first needed. One
						// that fails is recorded and the field is kept without it, so the next body is typed.
						var unit = requiredTypes().fieldInitializer(classDecl, field, type);
						initializer = unit.initializer;
						initializerContextWarnings = unit.warnings;
						if (unit.output != null && fieldUnits != null)
							fieldUnits.push(unit.output);
					}
				}
			}
			if (initializer != null && specialization == null && !field.isStatic)
				bodyTyper.noGcIslands.checkInitializer(classDecl, field.name, initializer);
			fieldNames.set(fieldSym, true);
			fields.push(reusedField != null && reusedField.metadata == field.metadata ? reusedField : {
				name: field.name,
				metadata: field.metadata,
				type: type,
				initializer: initializer,
				inlineValue: inlineValue,
				readAccess: field.readAccess,
				writeAccess: field.writeAccess,
				isStatic: field.isStatic,
				isInline: field.isInline,
				isFinal: field.isFinal,
				span: field.span,
				nullSafetyOff: NullSafety.turnsOff(field.metadata),
				warnings: initializerContextWarnings
			});
		}
		for (method in classDecl.methods) {
			if (method.name == "new" || method.isDynamic != true || (!method.isStatic
				&& DynamicMethods.inherited(session, classDecl, method.name)))
				continue;
			fields.push(DynamicMethods.field(session, classDecl.name, method, erasedSubstitutions));
		}
		var abstractOwner = compiler.semantic.TypeStatics.ownerOf(classDecl.name),
			abstractDecl = abstractOwner == null ? null : session.declarations.abstracts.get(abstractOwner);
		if (abstractDecl != null)
			for (method in abstractDecl.methods)
				if (method.isDynamic == true)
					fields.push(DynamicMethods.field(session, classDecl.name, method, [], abstractOwner));
		var propertyFacts = !isValue && !isNativeValue && classDecl.metadata.length == 0 ? NON_VALUE_FACTS
			: StructProperties.evaluate(session.declarations,
			TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), []));
		for (metadata in classDecl.metadata) {
			if (metadata.name == "flat" && !propertyFacts.flat)
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Struct "${classDecl.name}" asserts @:flat but field "${propertyFacts.flatPath}" is not Flat',
					metadata.span);
			if (metadata.name == "portable" && !propertyFacts.portable)
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Struct "${classDecl.name}" asserts @:portable but field "${propertyFacts.portablePath}" is not Portable',
					metadata.span);
		}
		var classSemanticSubstitutions:Map<String, CompilerType> = classDecl.typeParameters.length == 0
			? TypingContext.EMPTY_SUBSTITUTIONS : [
				for (parameter in classDecl.typeParameters)
					parameter => TTypeParameter(DeclarationId.of(classDecl.name), parameter)
			];
		for (interfaceType in classDecl.interfaces) {
			var interfaceInstance = session.declarations.resolve(interfaceType, classDecl.span,
				classSemanticSubstitutions),
				interfaceName = BodyTyper.inheritanceName(interfaceType);
			if (!session.interfaceDecls.exists(interfaceName)
				&& !StructProperties.isConstraintType(interfaceInstance)) {
				if (session.declarations.isToleratedSupertype(interfaceType, interfaceInstance))
					continue;
				throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
					UnresolvedNameKind.WantedInterface, interfaceName,
					classDecl.span));
			}
			ProgramDeclarationValidator.validateInterfaceImplementation(session, bodyTyper, classDecl,
				interfaceInstance, classSemanticSubstitutions, classDecl.span);
		}
		var declaredType = TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), [
			for (parameter in classDecl.typeParameters)
				TTypeParameter(DeclarationId.of(classDecl.name), parameter)
		]);
		ProgramDeclarationValidator.validateObservable(session, classDecl, declaredType, classSemanticSubstitutions,
			isValue, isNativeValue);
		ProgramDeclarationValidator.validateDeclaredConformance(session, classDecl, declaredType,
			classSemanticSubstitutions);
		if (specialization == null)
			session.declarations.validateInferredOverrides(classDecl);
		var baseName = ProgramOwnerSpecializer.requestBaseOwner(session, classDecl, erasedSubstitutions);
		var safety = session.nullSafety.declarationMode(classDecl.name),
			isNullSafe = safety == Strict || safety == StrictThreaded;
		return {
			name: specialization == null ? classDecl.name : specialization.name,
			genericParameters: specialization == null ? classDecl.typeParameters : [],
			specializationOrigin: specialization == null ? null : specialization.origin,
			specializationArguments: specialization == null ? null : specialization.typeArguments,
			isValue: isValue,
			// A generic struct, and one that holds one, has no layout to give native code; `FlatLayouts` works its layout out.
			isFlat: propertyFacts.native,
			isPortable: propertyFacts.portable && propertyFacts.native,
			isNativeValue: isNativeValue,
			isNullSafe: isNullSafe,
			nativeLayouts: [],
			base: baseName,
			erasedStorage: (isValue || isNativeValue) ? null : ProgramOwnerSpecializer.erasedStorage(session, classDecl,
				fields, classSemanticSubstitutions),
			interfaces: [
				for (interfaceType in classDecl.interfaces)
					if (!StructProperties.isConstraintSyntax(interfaceType)
					&& session.interfaceDecls.exists(BodyTyper.inheritanceName(interfaceType)))
					BodyTyper.inheritanceName(interfaceType)
			],
			fields: fields,
			methods: ProgramBodyTyping.typeClassMethods(this, classDecl, fields, selected, deferMethodBodies,
				erasedSubstitutions, specialization),
			span: classDecl.span
		};
	}

	public function typeOwnerShape(request:compiler.types
		.typing.TypeRepresentation.GenericOwnerRepresentation):TypedClass
		return ProgramOwnerSpecializer.typeOwnerShape(this, request);

	public function typeFieldInitializer(classDecl:AstClass, field:compiler.syntax.Ast.AstField,
			type:Null<CompilerType>, provisional:(CompilerType) -> Void):{
				initializer:TypedBody,
				warnings:Array<Diagnostic>,
				type:CompilerType
			} return ProgramBodyTyping.typeFieldInitializer(this, classDecl, field, type, provisional);

	public function inlineFieldType(classDecl:AstClass, field:compiler.syntax.Ast.AstField):CompilerType
		return ProgramBodyTyping.inlineFieldType(bodyTyper, classDecl, field);

	public function typeInferredFunction(fn:AstFunction, key:String,
			inference:DeclarationTypeTable.FunctionInference):DeclarationTypeTable.InferredFunction
		return ProgramBodyTyping.typeInferredFunction(this, fn, key, inference);
}

/**
 * What typed code reaches of the program's declared bodies: the functions it calls or takes as values, the statics it reads,
 * the constructors it calls, and every method of a class it constructs and of that class's bases, as the reachability walk
 * keeps a created class whole.
 */
class ReachedBodies {
	final created:SymbolMap<Bool> = new SymbolMap();
	final walkedGenerated:SymbolMap<Bool> = new SymbolMap();
	final program:compiler.syntax.Ast.AstProgram;
	final declares:Null<(String) -> Bool>;
	final classes:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstClass>;
	var walked = 0;

	/** The program's bodies, without `declares` to ask: made when first needed. */
	var bodies:Null<SymbolMap<Bool>> = null;

	/** See `KeptDeclarations.followRestored`. */
	final followRestored:Null<(String, String -> Void) -> Void>;

	public function new(program:compiler.syntax.Ast.AstProgram, declares:Null<(String) -> Bool>,
			classes:compiler.semantic.DeclarationTable<compiler.syntax.Ast.AstClass>,
			?followRestored:(String, String -> Void) -> Void) {
		this.program = program;
		this.followRestored = followRestored;
		this.declares = declares;
		this.classes = classes;
	}

	function classOf(name:String):Null<compiler.syntax.Ast.AstClass>
		return classes.exists(name) ? classes.get(name) : null;

	/** Whether `name` is a body the program declares: not an extern, nor a method of an extern class. */
	function declaredBody(name:String):Bool {
		var declares = this.declares;
		if (declares == null) {
			var made = bodies;
			if (made == null) {
				made = new SymbolMap();
				for (fn in program.functions)
					if (fn.isExtern != true)
						made.set(SymbolTable.intern(fn.name), true);
				for (declaration in program.abstracts)
					if (declaration.isExtern != true)
						for (method in declaration.methods)
							if (method.isExtern != true)
								made.set(SymbolTable.intern(declaration.name + "." + method.name), true);
				for (declaration in program.classes)
					if (declaration.isExtern != true)
						for (method in declaration.methods)
							if (method.isExtern != true)
								made.set(SymbolTable.intern(declaration.name + "." + method.name), true);
				bodies = made;
			}
			var sym = SymbolTable.known(name);
			return !sym.isNone() && made.exists(sym);
		}
		if (!declares(name))
			return false;
		var path = compiler.core.QualifiedName.parentOrEmpty(name), owner = path.isEmpty() ? null : classOf(path);
		if (owner == null)
			return true;
		if (owner.isExtern == true)
			return false;
		var method = compiler.core.QualifiedName.last(name);
		for (candidate in owner.methods)
			if (candidate.name == method)
				return candidate.isExtern != true;
		return true;
	}

	public function classNamed(name:String):Null<compiler.syntax.Ast.AstClass>
		return classOf(name);

	public function declaresAny(declaration:compiler.syntax.Ast.AstClass, names:Map<String, Bool>):Bool {
		for (method in declaration.methods)
			if (names.exists(declaration.name + "." + method.name))
				return true;
		return false;
	}

	/** Follow the body or the edges retained when registration released it. */
	public static function reachesOfFunction(fn:TypedFunction, note:(String) -> Void, create:(String) -> Void):Void {
		var body = fn.body;
		if (body != null)
			body.reaches(note, create);
		else if (fn.releasedReaches != null)
			fn.releasedReaches.follow(note, create);
	}

	/** Whether typed functions, generated ones (by name) or adapters were added since the last walk. */
	public function pending(functions:Array<TypedFunction>, generated:Array<Map<String, TypedFunction>>,
			adapters:SymbolMap<TypedClass>):Bool {
		if (walked < functions.length)
			return true;
		for (made in generated)
			for (name in made.keys()) {
				var nameSym = SymbolTable.known(name);
				if (nameSym.isNone() || !walkedGenerated.exists(nameSym))
					return true;
			}
		for (nameSym in adapters.keys())
			if (!walkedGenerated.exists(nameSym))
				return true;
		return false;
	}

	/**
	 * The declared bodies `absent` says this build lacks that the functions added since the last walk reach: those typed, and
	 * those the generators made, which the program lists once they are all made. A function `unchanged` says an earlier build
	 * made as it is had what it reaches typed then, and is not walked; nor is a generated one `unchangedGenerated` says the
	 * last build made the same. Of compilation units another program's build typed it: those are followed (`followRestored`).
	 */
	public function missing(functions:Array<TypedFunction>, generated:Array<Map<String, TypedFunction>>,
			adapters:SymbolMap<TypedClass>, absent:(String) -> Bool, unchanged:(TypedFunction) -> Bool,
			unchangedGenerated:(TypedFunction) -> Bool):Map<String, Bool> {
		final result:Map<String, Bool> = [], follow = followRestored;
		function lacks(name:String):Bool {
			if (result.exists(name))
				return true;
			if (!absent(name) || !declaredBody(name))
				return false;
			result.set(name, true);
			return true;
		}
		function followKept(name:String):Void
			if (follow != null)
				follow(name, reached -> lacks(reached));
		function note(name:String):Void
			if (!lacks(name))
				followKept(name);
		function create(name:String):Void {
			var seen = 0;
			var current:Null<String> = name;
			while (current != null && seen++ < 64) {
				var currentSym = SymbolTable.intern(current);
				if (created.exists(currentSym))
					break;
				created.set(currentSym, true);
				var declaration = classOf(current);
				if (declaration == null)
					return;
				for (method in declaration.methods)
					note(current + "." + method.name);
				current = switch declaration.base {
					case NamedType(base), AppliedType(base, _): base;
					default: null;
				};
			}
		}
		var changed:Array<TypedFunction> = [];
		while (walked < functions.length) {
			var fn = functions[walked++];
			if (!unchanged(fn))
				changed.push(fn);
			else
				followKept(fn.name);
		}
		var reachedNames = ReachedNames.of(changed, reachesOfFunction);
		for (name in reachedNames.noted.keys())
			note(name);
		for (name in reachedNames.created.keys())
			create(name);
		for (made in generated)
			for (name => fn in made) {
				var nameSym = SymbolTable.intern(name);
				if (!walkedGenerated.exists(nameSym)) {
					walkedGenerated.set(nameSym, true);
					if (!unchangedGenerated(fn))
						reachesOfFunction(fn, note, create);
					else
						followKept(name);
				}
			}
		for (nameSym => adapter in adapters)
			if (!walkedGenerated.exists(nameSym)) {
				walkedGenerated.set(nameSym, true);
				for (method in adapter.methods)
					reachesOfFunction(method, note, create);
			}
		if (compiler.core.Maps.isEmpty(result))
			return result;
		// Threads give the names in any order; what is typed for them must not depend on it.
		var names = [for (name in result.keys()) name];
		std.Comparison.sort(names);
		return [for (name in names) name => true];
	}
}
