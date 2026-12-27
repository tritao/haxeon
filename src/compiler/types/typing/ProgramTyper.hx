package compiler.types.typing;

import compiler.core.Maps;
import compiler.core.Symbol.SymbolId;
import compiler.core.Symbol.SymbolMap;
import compiler.core.Symbol.SymbolTable;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.runtime.BuiltinMethods;
import compiler.core.AllocationMeter;
import compiler.core.Diagnostic;
import compiler.core.DiagnosticCode;
import compiler.core.UnresolvedNameKind;
import compiler.core.Diagnostic.CompileError;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.ffi.hxi.HxiAbi.HxiTypeLayout;
import compiler.ffi.NativeLayout;
import compiler.semantic.DeclarationLifecycle.DeclarationStage;
import compiler.semantic.UnitKind;
import compiler.semantic.InterfaceFieldAccessors;
import compiler.semantic.SemanticProgram;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.AstFunctions;
import compiler.syntax.AstPredicates;
import compiler.types.DeclarationIndex;
import compiler.types.StructProperties;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.NativeConvention;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedClass;
import compiler.types.TypedAst.TypedEnum;
import compiler.types.TypedAst.TypedErasedStorage;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedFunctionRole;
import compiler.types.TypedAst.TypedInterface;
import compiler.types.TypedAst.TypedNative;
import compiler.types.TypedAst.TypedNativeLayout;
import compiler.types.TypedAst.TypedProgram;
import compiler.types.TypedBody;
import compiler.types.TypedTypeMap;
import compiler.types.analysis.AbstractConstructorNormalizer;
import compiler.types.analysis.Scope;
import compiler.types.typing.TypingMetrics.MeasuredTypedProgram;
import compiler.core.StdlibNames;
import compiler.types.IntrinsicMembers;
import compiler.types.typing.calls.BuiltinMethodCalls;
import compiler.types.typing.keypaths.KeyPathRuntime;
import compiler.types.typing.enums.EnumDynamicBox;
import compiler.types.typing.enums.EnumAbstractValues;
import compiler.types.typing.generators.ValueEqualityGenerator;
import compiler.types.typing.generators.HashGenerator;
import compiler.types.typing.generators.FlagsGenerator;
import compiler.types.typing.calls.DefaultArguments;
import compiler.types.typing.enums.EnumRuntimeType;
import compiler.types.typing.enums.EnumConformanceMethods;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.enums.RawEnumGenerator;
import compiler.types.typing.generators.JsonSchemaGenerator;
import compiler.types.typing.generators.TypeInfoGenerator;
import compiler.types.typing.generators.WireCodecGenerator;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.generators.CompareGenerator;
import compiler.types.typing.enums.EnumTextGenerator;
import compiler.types.typing.enums.EnumInterfaceAdapter;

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

	/**
	 * The methods of the specializations this build keeps as the last one typed them: what they reach was typed with them, so
	 * `typeReachedBodies` does not walk them.
	 */
	final keptSpecializationMethods:Map<String, Bool> = [];

	/**
	 * What the program reaches of owner specializations' members (`SpecializationMembers`): the notes of the code this build typed,
	 * and those of the units the last build's program kept (`KeptDeclarations.memberDemands`).
	 */
	final memberNotes:SymbolMap<Bool> = new SymbolMap();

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

	/** Whether this build keeps the last one's declarations (`keptTyped`), from which the generators make their functions. */
	var declarationsKept = false;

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

	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_STATEMENTS:Array<TypedStatement> = [];
	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_CELLS:Map<TypedLocal, String> = [];
	@:processWide("what a typed function without it shares: a typed function is only read once made")
	static final EMPTY_CAPTURES:Map<String, String> = [];
	static final NON_VALUE_FACTS:StructProperties.StructPropertyFacts = {
		flat: false,
		portable: false,
		flatPath: "",
		portablePath: ""
	};

	/**
	 * Types the program. A body (a function, a field initializer) whose typing fails is recorded and left out, and the other bodies are
	 * typed; the program then fails with every recorded error, before anything is generated from the bodies. An error outside the
	 * bodies (a declaration, a generated helper) stops typing where it is met, with the errors recorded before it.
	 */
	/**
	 * Whether a build that keeps the typed declarations of some modules (`unkeptSources`) makes the natives and the checks of each
	 * declaration again for every module: after a declaration changed, the kept modules' are not known to hold.
	 */
	public var setupAgain = false;

	/** Previous build's declared classes, by name, for reusing unchanged field initializers when no declarations are kept. */
	var previousClasses:Null<Map<String, TypedClass>> = null;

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
		session.keepsPartialBodies = keepCheckedBodies;
		this.previousSpecialization = previousSpecialization;
		this.invalidatedUnits = invalidated;
		this.typedProgram = semantic;
		this.scratchOwnerMethodUnit = null;
		try {
			var typed = typeProgramPhases(semantic, selected, requireMain, entryPoint, keptTyped, facts, retained,
				kept, entrySpan, defaults ?? [], unkeptSources, nativeOrder, lazySlots);
			session.failIfRecovered([]);
			return typed;
		} catch (error:CompileError) {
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
		var startedAt = Sys.time() * 1000.0;
		semantic.lifecycle.requireAtLeast(SignatureTyped);
		selectedBodies = selected;
		keptFunction = kept == null ? null : kept.keptFunction;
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
		if (keptTyped != null) {
			ProgramTyperReuse.bindCachedNativeLayouts(session, keptTyped.classes);
			cachedClassDeclarations = ProgramTyperReuse.cachedDeclarations(semantic.program.classes, keptTyped.classes);
			refreshing = ProgramTyperReuse.classesToRefresh(cachedClassDeclarations, keptTyped.classes, selected,
				owners, requiredTypes(), unkeptSources);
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
		validateEnums(program.enums, semantic.replacedEnums, owners, kept != null && kept.check);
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
				checkOverloads(fn, null);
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
							if ((!externClass && method.isExtern == true && isIntrinsic(classDecl, method)))
								continue;
							else if (externClass || method.isExtern == true) {
								var nativeName = method.name.indexOf(".") >= 0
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
				requireIntrinsics(classDecl);
				for (method in classDecl.methods)
					checkOverloads(method, classDecl);
				// An extern class's methods are natives, and so is an `extern` method without a body in any other class,
				// except an intrinsic: the compiler expands each call, so there is no native to bind.
				for (method in classDecl.methods)
					if (!externClass && method.isExtern == true && isIntrinsic(classDecl, method))
						continue;
					else if (externClass || method.isExtern == true) {
						if (!method.isStatic)
							BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
								'Extern instance method "${classDecl.name}.${method.name}" is not supported yet',
								method.span);
						var nativeName = method.name.indexOf(".") >= 0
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
							var nativeName = method.name.indexOf(".") >= 0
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
						var nativeName = method.name.indexOf(".") >= 0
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
					rejectNativeBinding(fn, fn.name);
			for (classDecl in program.classes)
				if ((!keptSetup || partialIndex == null || partialIndex.needsClass(classDecl.name, classDecl.span))
					&& classDecl.isExtern != true
					&& externTyper.nativeLibrary(classDecl.name, classDecl.metadata) == null)
					for (method in classDecl.methods)
						if (method.isExtern != true)
							rejectNativeBinding(method, classDecl.name + "." + method.name);
			for (abstractDecl in program.abstracts)
				if ((!keptSetup || partialIndex == null || partialIndex.isUnkeptSpan(abstractDecl.span))
					&& abstractDecl.isExtern != true)
					for (method in abstractDecl.methods)
						if (method.isExtern != true)
							rejectNativeBinding(method, abstractDecl.name + "." + method.name);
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
		var setupDoneAt = Sys.time() * 1000.0;
		var allocationAfterSetup = AllocationMeter.sample();
		if (!lazyKept && (keptTyped == null || partialKept || (kept != null && kept.check)))
			bodyTyper.checkNoReturnOverrides();
		var noReturnDoneAt = Sys.time() * 1000.0;
		var allocationAfterNoReturn = AllocationMeter.sample();
		// Body typing reads native layouts, and an unannotated declaration's body is typed as soon as its type is first needed.
		if (keptTyped == null)
			prepareNativeLayouts(program.classes);
		else if (partialKept && partialIndex != null) {
			var unkeptNativeClasses = [
				for (c in program.classes)
					if (partialIndex.needsClass(c.name, c.span)) c
			];
			if (unkeptNativeClasses.length > 0)
				prepareNativeLayouts(unkeptNativeClasses, keptTyped.classes);
		}
		if (requireMain && !(lazyKept && entryPoint != null && selected != null && !selected.exists(entryPoint))) {
			var main:Null<AstFunction> = entryPoint != null
				? session.signatures.get(entryPoint) : {var found = session.signatures.get("main");
			found != null ? found : session.signatures.get("Main.main");
			};
			if (main == null)
				throw new CompileError(new compiler.core.Diagnostic(DiagnosticCode.DECLARATION_CONFLICT,
					'Program must define executable entry point "${entryPoint == null ? "main" : entryPoint}"',
					entrySpan ?? session.declarations.fallbackSpan));
			var result = main.arguments.length == 0 ? bodyTyper.functionResultType(main, main.span) : TVoid,
				returnsIntOrVoid = switch result {
					case TInt, TVoid: true;
					default: false;
				};
			// An unannotated entry point whose body failed has no result type: its body's error is the one to report.
			var bodyFailed = AstFunctions.isInferred(main.result) && session.recoveredErrors.length > 0;
			if (main.arguments.length != 0 || (!returnsIntOrVoid && !bodyFailed))
				throw new CompileError(new compiler.core.Diagnostic(DiagnosticCode.DECLARATION_CONFLICT,
					'Executable entry point "${entryPoint == null ? main.name : entryPoint}" must take no arguments and return Int or Void',
					main.span));
		}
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
				: partialIndex == null ? ProgramTyperReuse.refreshCachedClasses(cachedClassDeclarations,
				keptTyped.classes,
				selected, refreshing,
				decl -> requestBaseOwner(decl, session.representation.erasedNominalSubstitutions(decl.name)),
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
			requestBaseOwner(declaration, session.representation.erasedNominalSubstitutions(declaration.name));
		var lastUnitNotes = kept == null ? null : kept.memberDemands;
		memberNotesSeeded = lastUnitNotes != null;
		if (lastUnitNotes != null)
			seedMemberNotes(lastUnitNotes, selected, carriedSpecializations,
				kept == null || kept.check ? null : kept.memberNoteSummary);
		else if (kept != null && kept.forEachKeptFunction != null)
			seedRestoredMemberNotes(kept.forEachKeptFunction, selected, carriedSpecializations);
		if (keptTyped != null && !partialKept)
			typedClasses = [for (cached in typedClasses) if (cached.specializationOrigin == null) cached];
		if (keptTyped == null || partialKept)
			for (enumDecl in typedEnums)
				if (!partialKept || partialIndex == null || partialIndex.needsEnum(enumDecl.name, enumDecl.span))
					for (caseDecl in enumDecl.cases)
						for (parameter in caseDecl.params)
							if (NativeLayout.containsNativeMemoryOnlyType(parameter))
								BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
									'C types and native records cannot be stored in a Haxe enum',
									caseDecl.span);
		if (keptTyped == null || partialKept) {
			var typedInterfaceByName:Null<SymbolMap<TypedInterface>> = null;
			if (lazyPartial) {
				var map = new SymbolMap<TypedInterface>();
				for (iface in typedInterfaces)
					map.set(SymbolTable.intern(iface.name), iface);
				typedInterfaceByName = map;
			}
			for (interfaceIndex in 0...program.interfaces.length) {
				var parsedIface = program.interfaces[interfaceIndex];
				if (partialKept && partialIndex != null
					&& !partialIndex.needsInterface(parsedIface.name, parsedIface.span))
					continue;
				var ifaceSym = typedInterfaceByName == null ? SymbolId.NONE : SymbolTable.known(parsedIface.name);
				var interfaceDecl = typedInterfaceByName != null
					? (ifaceSym.isNone() ? null : typedInterfaceByName.get(ifaceSym)) : typedInterfaces[interfaceIndex];
				if (interfaceDecl == null)
					continue;
				var parsedMethods = [for (method in parsedIface.methods) if (method.isDynamic != true) method];
				for (methodIndex in 0...interfaceDecl.methods.length) {
					var method = interfaceDecl.methods[methodIndex],
						parsedMethod = parsedMethods[methodIndex];
					for (argument in method.arguments)
						if (NativeLayout.containsNativeMemoryOnlyType(argument))
							BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
								'C types and native records cannot be passed by value in an interface',
								parsedMethod.span);
					if (NativeLayout.containsNativeMemoryOnlyType(method.result))
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
							'C types and native records cannot be returned by value in an interface',
							parsedMethod.span);
				}
			}
		}
		if (keptTyped == null)
			typedClasses = layoutNativeClasses(typedClasses);
		else if (partialKept) {
			var hasUnkeptNative = false;
			for (cls in typedClasses)
				if ((cls.isNativeValue || cls.isFlat) && cls.nativeLayouts.length == 0) {
					hasUnkeptNative = true;
					break;
				}
			if (hasUnkeptNative)
				typedClasses = layoutNativeClasses(typedClasses);
			else
				ProgramTyperReuse.bindCachedNativeLayouts(session, typedClasses);
		}
		var metadataDoneAt = Sys.time() * 1000.0;
		var allocationAfterMetadata = AllocationMeter.sample();
		// Each body is a unit typed into its own output; the outputs are merged in declaration order once all are typed.
		// Reversed, the three groups of bodies are typed last first as well as each group's bodies.
		var moduleFunctions:Array<TypedFunction> = [],
			abstractFunctions:Array<TypedFunction> = [],
			classUnits:Array<TypingOutput> = [],
			functionUnits:Array<TypingOutput> = [],
			abstractUnits:Array<TypingOutput> = [];
		if (reverseTypingOrder) {
			abstractFunctions = typeAbstractFunctions(program.abstracts, selected, selectedOwners, abstractUnits);
			moduleFunctions = typeModuleFunctions(program.functions, selected, functionUnits);
		}
		// After a declaration changed, the classes typed again had their bodies left for now, as a build that keeps no declaration
		// leaves them: every declaration's errors come before any body's.
		if (keptTyped == null || (partialKept && setupAgain && !lazyPartial))
			typedClasses = typeClassBodies(program, typedClasses, selected, classUnits);
		var classBodiesDoneAt = Sys.time() * 1000.0;
		var allocationAfterClassBodies = AllocationMeter.sample();
		if (!reverseTypingOrder) {
			moduleFunctions = typeModuleFunctions(program.functions, selected, functionUnits);
			abstractFunctions = typeAbstractFunctions(program.abstracts, selected, selectedOwners, abstractUnits);
		}
		checkNativeBoundBodies(program, selected, selectedOwners);
		checkEnumMethods(program.enums, selected, selectedOwners);
		checkDefaults(defaults);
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
			var conversion = session.programOutput.closureConversion;
			session.failIfRecovered(typedFunctions.concat([
				for (index in 0...conversion.generatedFunctionCount())
					conversion.generatedFunction(index)
			]));
		}
		var functionBodiesDoneAt = Sys.time() * 1000.0;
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
				: TypeRepresentation.aliasesByOwner(retained.declarations.genericOwnerAliases),
			ownerIndex = 0,
			generatedIndex = 0,
			pathClassIndex = 0,
			enumIndex = 0;
		var keyPaths = new KeyPathRuntime(session, typedClasses);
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
					var fn = session.programOutput.closureConversion.generatedFunction(generatedIndex++);
					typedFunctions.push(fn);
					assembler.registerFunction(fn);
				}
				if (enumIndex < session.enumRepresentations.count())
					continue;
				if (ownerIndex >= session.representation.genericOwnerRequestCount())
					break;
				var request = session.representation.genericOwnerRequest(ownerIndex++);
				var carriedSpecs = carriedSpecializations;
				if (carriedSpecs != null && carriedSpecs.exists(request.name))
					continue;
				var declaration = ownerDeclaration(request.origin);
				if (declaration == null)
					throw new InternalError('Missing generic owner declaration "${request.origin}"');
				final ownerDecl:AstClass = declaration;
				var kept = ProgramTyperReuse.keptSpecialization(retained, request),
					onDemand = demandsMembers(ownerDecl);
				// A specialization kept with a member the program no longer asks for is completed again, without it.
				if (kept != null && onDemand) {
					readMemberNotes(typedClasses, typedFunctions, [], new SymbolMap(), memberNotesSeeded);
					if (!hasOnlyWanted(ownerDecl, request.name, kept.typed))
						kept = null;
				}
				var keptOutput = kept == null ? null : kept.output,
					keepsSpecialization = false,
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
					var previousSpec = previousSpecialization == null ? null : previousSpecialization(request.name);
					specialization = session.typeOwnerSpecializationParts(request.name, ownerDecl,
						() -> completeOwner(ownerDecl, request, previousSpec, aliases),
						onDemand ? member -> SpecializationMembers.waits(ownerDecl,
						member.substr(request.name.length + 1)) : null);
				}
				var specialized = specialization.typed;
				typedClasses.push(specialized);
				for (method in specialized.methods)
					typedFunctions.push(method);
				var demandOwner:Null<DemandOwner> = null;
				if (onDemand) {
					var members = new SymbolMap<Bool>();
					for (method in specialized.methods)
						members.set(SymbolTable.intern(method.name.substr(request.name.length + 1)), true);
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
				var registration = assembler.registerSpecialization(specialized, specialization.registration);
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
			return session.programOutput.requests.count() + Lambda.count(session.keyPaths.definitions)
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
				specializations: retained.specializations
			}, carryClasses, keptSpecializationMethods, carriedSpecializations, carriedEnumSpecializations, typedEnums))
				{
				typedClasses.push(carried);
				assembler.registerClass(carried);
			}
		}
		while (true) {
			drainRuntimeTypes();
			reflectNewClasses();
			typeReachedBodies(reached, program, typedClasses, typedFunctions, generatedNow(), enumAdapters);
			takeReached();
			drainRuntimeTypes();
			while (typeDemandedMembers(typedClasses, typedFunctions, generatedNow(), enumAdapters,
				ownerSpecializations))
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
				&& (selectedBodies == null || !typesBodies
				|| !reached.pending(typedFunctions, generatedNow(), enumAdapters))
				&& !membersPending(typedClasses, typedFunctions, generatedNow(), enumAdapters))
				break;
		}
		function appendSorted(generated:Map<String, TypedFunction>):Void {
			var names = [for (name in generated.keys()) name];
			names.sort(Reflect.compare);
			for (name in names) {
				var fn = generated.get(name);
				if (fn != null)
					typedFunctions.push(fn);
			}
		}
		appendSorted(flagMethods);
		appendSorted(rawMethods);
		appendSorted(codecs);
		var adapterNames = [for (sym in enumAdapters.keys()) sym.name()];
		adapterNames.sort(Reflect.compare);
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
		appendSorted(enumMethods);
		appendSorted(hashes);
		appendSorted(compares);
		appendSorted(equalities);
		appendSorted(classCreators);
		appendSorted(enumTexts);
		appendSorted(typeInfos);
		var nativeTypeDescriptors = semantic.isLazy ? [] : bodyTyper.expressionTyper.nativeTypeDescriptors();
		var generatedDoneAt = Sys.time() * 1000.0;
		var allocationAfterGenerated = AllocationMeter.sample();
		// Every call is typed, so an abstract's member no code called is checked alone; its lint facts join the program's.
		var checkedBodies = session.takeCheckedBodies();
		semantic.lifecycle.advanceAll(BodyTyped);
		var bodyTransitionDoneAt = Sys.time() * 1000.0;
		var result:TypedProgram = assembler.assemble(typedEnums, typedInterfaces, typedClasses, typedFunctions,
			typedNatives, nativeTypeDescriptors);
		compiler.types.analysis.ParallelSafetyChecker.checkSemantic(semantic, result,
			kept == null ? null : kept.parallelCache);
		var assemblyDoneAt = Sys.time() * 1000.0;
		var allocationAfterAssembly = AllocationMeter.sample();
		semantic.lifecycle.advanceAll(Finalized);
		var finalizationDoneAt = Sys.time() * 1000.0;
		var typedRuntimeDependencies = assembler.runtimeDependencies();
		var allocationAfterFinalize = AllocationMeter.sample();
		var inferredSignatures = requiredTypes().typedSignatures();
		requiredTypes().endTyping();
		previousClasses = null;
		return {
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

	/** Whether the specializations of `declaration` type and keep only the members their program reaches. */
	inline function demandsMembers(declaration:AstClass):Bool
		return demandDeclarations.has(declaration.name);

	/** Whether the program reaches member `method` of `owner`, a specialization of `declaration` (`SpecializationMembers.wanted`). */
	inline function memberWanted(declaration:AstClass, method:AstFunction, owner:String):Bool
		return SpecializationMembers.wanted(declaration, method, owner, note -> {
			var sym = SymbolTable.known(note);
			!sym.isNone() && memberNotes.exists(sym);
		});

	/**
	 * Whether every member `typed`, specialization `owner` of `declaration`, has is one the program asks for: by what the code
	 * read so far asks for, or by what the members it asks for ask for in turn.
	 */
	function hasOnlyWanted(declaration:AstClass, owner:String, typed:TypedClass):Bool {
		var declared = new SymbolMap<AstFunction>();
		for (method in declaration.methods)
			if (!method.isStatic)
				declared.set(SymbolTable.intern(method.name), method);
		var asked = new SymbolMap<Bool>(),
			has = (note:String) -> {
				var sym = SymbolTable.known(note);
				!sym.isNone() && (memberNotes.exists(sym) || asked.exists(sym));
			},
				wanted = new SymbolMap<Bool>(),
				found = true;
		while (found) {
			found = false;
			for (fn in typed.methods) {
				var fnSym = SymbolTable.intern(fn.name);
				if (wanted.exists(fnSym))
					continue;
				var methodSym = SymbolTable.known(fn.name.substr(owner.length + 1)),
					method = methodSym.isNone() ? null : declared.get(methodSym);
				if (method == null || SpecializationMembers.wanted(declaration, method, owner, has)) {
					wanted.set(fnSym, true);
					SpecializationMembers.notesOfFunction(fn, demandDeclarations,
						note -> asked.set(SymbolTable.intern(note), true));
					found = true;
				}
			}
		}
		for (fn in typed.methods) {
			var fnSym = SymbolTable.known(fn.name);
			if (fnSym.isNone() || !wanted.exists(fnSym))
				return false;
		}
		return true;
	}

	/**
	 * Starts `memberNotes` from what the units of the last build's program reached (`KeptDeclarations.memberDemands`), but for the
	 * units this build types again, whose notes it reads as it types them, and the members of owner specializations, whose notes
	 * it reads as it keeps them (`readMemberNotes`), unless they are carried as they are.
	 */
	function seedMemberNotes(units:Map<String, Array<String>>, selected:Null<Map<String, Bool>>,
			carried:Null<Map<String, TypedClass>>,
			?noteSummary:compiler.compilation.ProgramUnits.MemberNoteSummary):Void {
		var invalidated:Map<String, Bool> = invalidatedUnits ?? [], typedAgain:Map<String, Bool> = selected ?? [];
		if (noteSummary != null) {
			var excluded:Map<String, Bool> = [], excludedCount = 0;
			for (name in typedAgain.keys()) {
				if (!excluded.exists(name)) {
					excluded.set(name, true);
					excludedCount++;
				}
				var nested = noteSummary.lambdasByOuter.get(name);
				if (nested != null)
					for (lambdaUnit in nested)
						if (!excluded.exists(lambdaUnit)) {
							excluded.set(lambdaUnit, true);
							excludedCount++;
						}
			}
			for (name in invalidated.keys())
				if (!excluded.exists(name)) {
					excluded.set(name, true);
					excludedCount++;
				}
			if (excludedCount <= 512) {
				var subtracted = new SymbolMap<Int>();
				for (unit in excluded.keys()) {
					var notes = units.get(unit);
					if (notes != null && notes.length > 0) {
						var split = unit.lastIndexOf(">.");
						if (split < 0 || !compiler.semantic.GeneratedNames.inOwnerSpecialization(unit))
							for (note in notes) {
								var sym = SymbolTable.intern(note);
								subtracted.set(sym, (subtracted.get(sym) ?? 0) + 1);
							}
					}
				}
				for (sym => count in noteSummary.counts)
					if (count > (subtracted.get(sym) ?? 0))
						memberNotes.set(sym, true);
				if (carried != null)
					for (unit in noteSummary.waitingUnits) {
						if (typedAgain.exists(unit) || invalidated.exists(unit)
							|| (compiler.semantic.LambdaName.is(unit)
							&& typedAgain.exists(compiler.semantic.LambdaName.outermost(unit))))
							continue;
						var split = unit.lastIndexOf(">.");
						if (split < 0 || !carried.exists(unit.substr(0, split + 1)))
							continue;
						var notes = units.get(unit);
						if (notes != null)
							for (note in notes)
								memberNotes.set(SymbolTable.intern(note), true);
					}
				return;
			}
		}
		for (unit => notes in units) {
			if (typedAgain.exists(unit) || invalidated.exists(unit)
				|| (compiler.semantic.LambdaName.is(unit)
				&& typedAgain.exists(compiler.semantic.LambdaName.outermost(unit))))
				continue;
			var split = unit.lastIndexOf(">.");
			if (split >= 0 && compiler.semantic.GeneratedNames.inOwnerSpecialization(unit)
				&& (carried == null || !carried.exists(unit.substr(0, split + 1))))
				continue;
			for (note in notes)
				memberNotes.set(SymbolTable.intern(note), true);
		}
	}

	/**
	 * Seeds `memberNotes` from functions restored from disk (`StoredModules`) when a session restarted without an in-memory
	 * `ProgramUnitsMark.unitNotes`, skipping units selected or invalidated for this build and uncarried specialization members.
	 */
	function seedRestoredMemberNotes(forEach:(TypedFunction -> Void) -> Void, selected:Null<Map<String, Bool>>,
			carried:Null<Map<String, TypedClass>>):Void {
		var invalidated:Map<String, Bool> = invalidatedUnits ?? [],
			typedAgain:Map<String, Bool> = selected ?? [],
			declarations = demandDeclarations;
		function note(name:String):Void
			memberNotes.set(SymbolTable.intern(name), true);
		forEach(fn -> {
			var unit = fn.name, origin = fn.origin;
			if (typedAgain.exists(unit) || invalidated.exists(unit)
				|| (compiler.semantic.LambdaName.is(unit)
				&& typedAgain.exists(compiler.semantic.LambdaName.outermost(unit)))
				|| (origin != null && typedAgain.exists(origin)))
				return;
			var owner = fn.physicalOwner;
			if (owner != null) {
				var carriedSpecs = carried;
				if (carriedSpecs == null || !carriedSpecs.exists(owner))
					return;
			}
			SpecializationMembers.notesOfFunction(fn, declarations, note);
		});
	}

	/**
	 * Reads what the code this build typed since the last read reaches of owner specializations' members into `memberNotes`: its
	 * functions, the generated ones, the adapters' methods and the classes' static initializers. Code an earlier build typed as
	 * it is gave its notes to `memberNotes` when `skipsKept` (`seedMemberNotes`), and is not read again, but for the members of
	 * owner specializations, which are read as they are kept; without those notes, all of it is read.
	 */
	function readMemberNotes(typedClasses:Array<TypedClass>, typedFunctions:Array<TypedFunction>,
			generated:Array<Map<String, TypedFunction>>, adapters:SymbolMap<TypedClass>, skipsKept:Bool):Void {
		var keptFn = keptFunction, declarations = demandDeclarations;
		function note(name:String):Void
			memberNotes.set(SymbolTable.intern(name), true);
		while (memberWalked < typedFunctions.length) {
			var fn = typedFunctions[memberWalked++];
			if (!skipsKept || fn.physicalOwner != null
				|| !(keptSpecializationMethods.exists(fn.name) || (keptFn != null && keptFn(fn.name) == fn)))
				SpecializationMembers.notesOfFunction(fn, declarations, note);
		}
		for (made in generated)
			for (name => fn in made) {
				var nameSym = SymbolTable.intern(name);
				if (!memberWalkedGenerated.exists(nameSym)) {
					memberWalkedGenerated.set(nameSym, true);
					if (!skipsKept || !(declarationsKept && keptFn != null && keptFn(fn.name) != null))
						SpecializationMembers.notesOfFunction(fn, declarations, note);
				}
			}
		for (nameSym => adapter in adapters)
			if (!memberWalkedGenerated.exists(nameSym)) {
				memberWalkedGenerated.set(nameSym, true);
				for (method in adapter.methods)
					SpecializationMembers.notesOfFunction(method, declarations, note);
			}
		var previous = previousClasses;
		while (memberClassesWalked < typedClasses.length) {
			var typed = typedClasses[memberClassesWalked++];
			if (skipsKept && previous != null && previous.get(typed.name) == typed)
				continue;
			for (field in typed.fields) {
				var initializer = field.initializer;
				if (field.isStatic && initializer != null)
					SpecializationMembers.notesOfInitializer(initializer, declarations, note);
			}
		}
	}

	/** Whether code this build typed has not been read for `memberNotes` yet (`readMemberNotes`). */
	function membersPending(typedClasses:Array<TypedClass>, typedFunctions:Array<TypedFunction>,
			generated:Array<Map<String, TypedFunction>>, adapters:SymbolMap<TypedClass>):Bool {
		if (demandOwners.isEmpty())
			return false;
		if (memberWalked < typedFunctions.length || memberClassesWalked < typedClasses.length)
			return true;
		for (made in generated)
			for (name in made.keys()) {
				var nameSym = SymbolTable.known(name);
				if (nameSym.isNone() || !memberWalkedGenerated.exists(nameSym))
					return true;
			}
		for (nameSym in adapters.keys())
			if (!memberWalkedGenerated.exists(nameSym))
				return true;
		return false;
	}

	/**
	 * Types the members of this build's owner specializations that the code typed so far reaches and that they do not have yet
	 * (`SpecializationMembers`), and gives each specialization its members in declaration order; true when it typed one.
	 */
	function typeDemandedMembers(typedClasses:Array<TypedClass>, typedFunctions:Array<TypedFunction>,
			generated:Array<Map<String, TypedFunction>>, adapters:SymbolMap<TypedClass>,
			ownerSpecializations:Array<RetainedFromPrevious.OwnerSpecialization>):Bool {
		if (demandOwners.isEmpty())
			return false;
		readMemberNotes(typedClasses, typedFunctions, generated, adapters, keptFunction != null && memberNotesSeeded);
		var typedAny = false,
			names = [for (sym in demandOwners.keys()) sym.name()];
		names.sort(Reflect.compare);
		for (name in names) {
			var owner = demandOwners.get(SymbolTable.intern(name));
			if (owner == null)
				continue;
			var declaration = owner.declaration,
				made = new SymbolMap<TypedFunction>(),
				madeList:Array<TypedFunction> = [],
				outputs:Array<{name:String, output:TypingOutput}> = [],
				cacheable = true;
			for (method in declaration.methods) {
				var methodSym = SymbolTable.intern(method.name);
				if (method.isStatic || owner.members.exists(methodSym) || method.isExtern == true
					|| BodyTyper.isGeneric(method) || !memberWanted(declaration, method, name))
					continue;
				var typed = typeOwnerMember(owner, method);
				made.set(methodSym, typed.fn);
				madeList.push(typed.fn);
				owner.members.set(methodSym, true);
				var output = typed.output;
				if (output != null)
					outputs.push({name: typed.fn.name, output: output});
				if (!typed.cacheable)
					cacheable = false;
			}
			if (madeList.length == 0)
				continue;
			typedAny = true;
			var current = typedClasses[owner.index],
				methods:Array<TypedFunction> = [],
				existing = new SymbolMap<TypedFunction>(),
				placed = new SymbolMap<Bool>();
			for (fn in current.methods)
				existing.set(SymbolTable.intern(fn.name), fn);
			for (method in declaration.methods) {
				var fn = made.get(SymbolTable.intern(method.name));
				if (fn == null) {
					var existingSym = SymbolTable.known(name + "." + method.name);
					if (!existingSym.isNone())
						fn = existing.get(existingSym);
				}
				if (fn != null) {
					var fnSym = SymbolTable.intern(fn.name);
					if (!placed.exists(fnSym)) {
						placed.set(fnSym, true);
						methods.push(fn);
					}
				}
			}
			for (fn in current.methods) {
				var fnSym = SymbolTable.known(fn.name);
				if (fnSym.isNone() || !placed.exists(fnSym))
					methods.push(fn);
			}
			var replaced = SpecializationMembers.withMethods(current, methods);
			typedClasses[owner.index] = replaced;
			for (fn in madeList) {
				typedFunctions.push(fn);
				assembler.registerFunction(fn);
			}
			if (owner.record >= 0) {
				var record = ownerSpecializations[owner.record], recordOutputs = record.methodOutputs;
				// One whose members' typing cannot be kept is completed again by the next build (`completeOwner`).
				ownerSpecializations[owner.record] = {
					typed: replaced,
					output: cacheable ? record.output : null,
					methodOutputs: cacheable && recordOutputs != null ? recordOutputs.concat(outputs) : null,
					registration: cacheable ? assembler.registerSpecialization(replaced, null) : null
				};
			}
		}
		return typedAny;
	}

	/** Types member `method` of owner specialization `owner` in a unit of its own, as `completeOwner` types each member. */
	function typeOwnerMember(owner:DemandOwner, method:AstFunction):{
		fn:TypedFunction,
		output:Null<TypingOutput>,
		cacheable:Bool
	} {
		var declaration = owner.declaration,
			request = session.representation.withSubstitutions(owner.request),
			methodName = request.name + "." + method.name,
			keyPaths = session.keyPathDefinitionCount(),
			unit = session.beginUnit(),
			typed:TypedFunction;
		try {
			typed = (declaration.typeParameters.length > 0
				&& request.policies.indexOf(compiler.semantic.GenericSpecializationPolicy.CONSTRAINED) < 0)
				? elaboratedMethod(declaration.name, method, request.substitutions, request)
				: bodyTyper.typeFunction(method, declaration.name, method.isStatic, request.substitutions, methodName,
				null,
				request.name, request.typeArguments);
		} catch (error:haxe.Exception) {
			session.endUnit(unit);
			throw error;
		}
		session.endUnit(unit);
		var cacheable = session.keyPathDefinitionCount() == keyPaths;
		if (unit.isEmpty())
			return {fn: typed, output: null, cacheable: cacheable};
		session.mergeUnits([unit]);
		return {fn: typed, output: cacheable ? unit : null, cacheable: cacheable};
	}

	/**
	 * Types the bodies of the program's own declarations that typed code calls and this build left out
	 * (docs/design/DEMAND_TYPING.md): what demand selection did not foresee, such as a static a specialization calls or a class a
	 * generated codec constructs. A body an earlier build typed is kept, not typed again.
	 */
	function typeReachedBodies(reached:ReachedBodies, program:compiler.syntax.Ast.AstProgram,
			typedClasses:Array<TypedClass>, typedFunctions:Array<TypedFunction>,
			generated:Array<Map<String, TypedFunction>>, adapters:SymbolMap<TypedClass>):Void {
		var selected = selectedBodies;
		if (selected == null || !typesBodies)
			return;
		final selectedMap:Map<String, Bool> = selected;
		while (true) {
			var keptFunction = this.keptFunction;
			var missing = reached.missing(typedFunctions,
				generated,
				adapters,
				name -> {
					var keptFn = keptFunction;
					!selectedMap.exists(name) && (keptFn == null || keptFn(name) == null);
				},
					fn -> {
				var keptFn = keptFunction;
				keptSpecializationMethods.exists(fn.name) || (keptFn != null && keptFn(fn.name) == fn);
			},
				// Made from the same declarations, a generated function the last build had is the one it made.
				fn -> {
				var keptFn = keptFunction;
				declarationsKept && keptFn != null && keptFn(fn.name) != null;
			});
			if (Maps.isEmpty(missing))
				return;
			for (name in missing.keys())
				selected.set(name, true);
			var units:Array<TypingOutput> = [], made:Array<TypedFunction> = [];
			for (fn in typeModuleFunctions(program.functions, missing, units))
				made.push(fn);
			for (fn in typeAbstractFunctions(program.abstracts, missing, ProgramTyperReuse.selectedOwners(missing),
				units))
				made.push(fn);
			// A missing method is named under its class, so only the classes those names are under are asked about their methods.
			var changedClasses:Array<TypedClass> = [],
				owners = [for (name in missing.keys()) compiler.core.QualifiedName.parentOrEmpty(name) => true];
			for (index in 0...typedClasses.length) {
				var typed = typedClasses[index];
				if (!owners.exists(typed.name) || typed.specializationOrigin != null)
					continue;
				var declaration = reached.classNamed(typed.name);
				if (declaration == null || !reached.declaresAny(declaration, missing))
					continue;
				var methods = typeClassMethods(declaration, typed.fields, missing, false,
					session.representation.erasedNominalSubstitutions(declaration.name), null, units, typed.methods);
				for (method in methods)
					if (missing.exists(method.name))
						made.push(method);
				var replaced:TypedClass = {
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
					methods: methods,
					span: typed.span
				};
				typedClasses[index] = replaced;
				changedClasses.push(replaced);
			}
			session.mergeUnits(units);
			if (session.recoveredErrors.length > 0)
				session.failIfRecovered(typedFunctions.concat(made));
			for (fn in made)
				typedFunctions.push(fn);
			assembler.registerProgramTypes(made, changedClasses, [], [], []);
		}
	}

	function isExternClass(declaration:AstClass):Bool
		return declaration.isExtern == true
			|| externTyper.nativeLibrary(declaration.name, declaration.metadata) != null;

	/**
	 * The generic class `name` as the program has it now, not the declaration the index validated: its specializations are made
	 * from its current methods, by which their bodies are typed and their inferred signatures are found (`DeclarationKeys`).
	 */
	function ownerDeclaration(name:String):Null<AstClass> {
		var declaration = session.classDecls.entry(name), program = typedProgram;
		return declaration == null || program == null ? declaration : program.currentClass(declaration);
	}

	/**
	 * The shape of the owner specialization `request`, typed when the owner is first requested: its fields' types, base, interfaces
	 * and method signatures, without initializers or bodies, which the drain types later (ADR 0036).
	 */
	public function typeOwnerShape(request:compiler.types
		.typing.TypeRepresentation.GenericOwnerRepresentation):TypedClass {
		// A kept specialization is its own shape; typing the shape again would write its unit's record over the one that typed it.
		var kept = ProgramTyperReuse.keptSpecialization(retained, request);
		if (kept != null)
			return kept.typed;
		final declaration = ownerDeclaration(request.origin);
		if (declaration == null)
			throw new InternalError('Missing generic owner declaration "${request.origin}"');
		return session.typeOwnerShape(request.name, declaration, () -> typeClass(declaration, null, true, request));
	}

	/**
	 * Whether the previous build's shape, fields, initializers and method signatures for owner specialization `request` still
	 * hold, so only invalidated methods need to be retyped while unchanged methods keep their previous `TypedFunction` and
	 * `TypingOutput`.
	 */
	function canReuseOwnerShape(declaration:AstClass,
			request:compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation,
			previous:Null<RetainedFromPrevious.OwnerSpecialization>):Bool {
		if (previous == null || previous.output == null || previous.methodOutputs == null
			|| previous.typed.specializationOrigin != request.origin || invalidatedUnits == null)
			return false;
		var recorder = session.declarations.reads;
		if (recorder == null || recorder.unitsOnly)
			return false;
		var facts = recorder.facts,
			ownerRecord = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
				request.name));
		if (ownerRecord == null)
			return false;
		var methodUnits:Map<Int, Bool> = [];
		for (method in previous.typed.methods) {
			var id = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, method.name);
			if (id >= 0)
				methodUnits.set(id, true);
		}
		var methodBodies:Map<Int, Bool> = [];
		for (method in declaration.methods)
			if (!method.isStatic) {
				var id = facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Body,
					declaration.name + "." + method.name);
				if (id >= 0)
					methodBodies.set(id, true);
			}
		for (fact in ownerRecord.reads) {
			if (methodUnits.exists(fact) || methodBodies.exists(fact))
				continue;
			if (facts.latestChange(fact) > ownerRecord.revision)
				return false;
		}
		return true;
	}

	/**
	 * Whether `previous` and `shape` have compatible class headers/representations for reusing unchanged specialized methods
	 * even when `canReuseOwnerShape` was false (e.g. a private field or method was added/removed on the generic class).
	 */
	static function compatibleOwnerForMethodReuse(previous:TypedClass, shape:TypedClass):Bool {
		if (previous.name != shape.name || previous.specializationOrigin != shape.specializationOrigin
			|| previous.base != shape.base || previous.isValue != shape.isValue || previous.isFlat != shape.isFlat
			|| previous.isPortable != shape.isPortable || previous.isNativeValue != shape.isNativeValue
			|| previous.isNullSafe != shape.isNullSafe
			|| previous.interfaces.length != shape.interfaces.length)
			return false;
		for (i in 0...shape.interfaces.length)
			if (previous.interfaces[i] != shape.interfaces[i])
				return false;
		var leftStorage = previous.erasedStorage, rightStorage = shape.erasedStorage;
		if ((leftStorage == null) != (rightStorage == null))
			return false;
		if (leftStorage != null && rightStorage != null) {
			if (leftStorage.parameters.length != rightStorage.parameters.length
				|| leftStorage.arrays.length != rightStorage.arrays.length
				|| leftStorage.baseArguments.length != rightStorage.baseArguments.length)
				return false;
			for (i in 0...leftStorage.parameters.length)
				if (leftStorage.parameters[i] != rightStorage.parameters[i])
					return false;
			for (i in 0...leftStorage.arrays.length)
				if (leftStorage.arrays[i].field != rightStorage.arrays[i].field
					|| !TypeRelations.equals(leftStorage.arrays[i].element, rightStorage.arrays[i].element))
					return false;
			for (i in 0...leftStorage.baseArguments.length)
				if (!TypeRelations.equals(leftStorage.baseArguments[i], rightStorage.baseArguments[i]))
					return false;
		}
		return true;
	}

	/**
	 * Whether `prevFields` and `nextFields` have the exact same non-static initialized fields (same names, types, and unchanged
	 * `Initializer` facts since the constructor's last typing) so a specialized constructor need not be retyped when only
	 * an uninitialized field or unrelated method changed.
	 */
	function sameInstanceInitializers(prevFields:Array<TypedField>, nextFields:Array<TypedField>,
			originName:String, ctorName:String):Bool {
		var recorder = session.declarations.reads;
		if (recorder == null || recorder.unitsOnly)
			return false;
		var facts = recorder.facts,
			ctorRecord = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit, ctorName));
		if (ctorRecord == null)
			return false;
		var pi = 0, ni = 0;
		while (true) {
			while (pi < prevFields.length && (prevFields[pi].isStatic || prevFields[pi].initializer == null))
				pi++;
			while (ni < nextFields.length && (nextFields[ni].isStatic || nextFields[ni].initializer == null))
				ni++;
			var pDone = pi >= prevFields.length, nDone = ni >= nextFields.length;
			if (pDone || nDone)
				return pDone == nDone;
			var pf = prevFields[pi++], nf = nextFields[ni++];
			if (pf.name != nf.name || !TypeRelations.equals(pf.type, nf.type))
				return false;
			var initFact = facts.memberId(compiler.semantic.DeclarationFacts.FactAspect.Initializer, originName,
				nf.name);
			if (facts.latestChange(initFact) > ctorRecord.revision)
				return false;
		}
	}

	/** Whether specialized method `methodName` (from `originName.memberName`) can be reused unchanged from the previous build. */
	function canReuseOwnerMethod(originName:String, memberName:String, methodName:String):Bool {
		if (invalidatedUnits == null || invalidatedUnits.exists(methodName))
			return false;
		var recorder = session.declarations.reads;
		if (recorder == null || recorder.unitsOnly)
			return false;
		var facts = recorder.facts,
			methodRecord = facts.unitRecord(facts.existing(compiler.semantic.DeclarationFacts.FactAspect.Unit,
				methodName));
		if (methodRecord == null || facts.firstChanged(methodRecord) >= 0)
			return false;
		var bodyFact = facts.memberId(compiler.semantic.DeclarationFacts.FactAspect.Body, originName, memberName),
			sigFact = facts.memberId(compiler.semantic.DeclarationFacts.FactAspect.Signature, originName, memberName);
		return facts.latestChange(bodyFact) <= methodRecord.revision
			&& facts.latestChange(sigFact) <= methodRecord.revision;
	}

	function completeOwnerFields(declaration:AstClass,
			request:compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation,
			shape:TypedClass):Array<TypedField> {
		var substitutions = request.substitutions,
			declaredFields = [for (field in declaration.fields) field.name => field],
			fields:Array<TypedField> = [];
		for (field in shape.fields) {
			var declared = declaredFields.get(field.name),
				parsedInitializer = declared == null ? null : declared.initializer;
			if (declared == null || parsedInitializer == null || field.isDynamicMethod == true) {
				fields.push(field);
				continue;
			}
			var initializer:TypedBody, warnings:Array<compiler.core.Diagnostic>;
			// A specialization for a constrained parameter is typed for its arguments, as its methods are (ADR 0032).
			if (!field.isStatic
				&& request.policies.indexOf(compiler.semantic.GenericSpecializationPolicy.CONSTRAINED) < 0) {
				var typed = elaboratedInitializer(declaration, declared, UnitKind.initializer(request.name, field.name),
					substitutions, session.declarations.types.fieldType(declaration.name, declared,
					BodyTyper.declarationTypeSubstitutions(declaration.name, declaration.typeParameters)), _ -> {});
				initializer = typed.initializer;
				warnings = typed.warnings;
			} else {
				var initializerContext = bodyTyper.enterBody(UnitKind.initializer(request.name, field.name),
					substitutions,
					declaration.name),
					scope = new Scope();
				initializerContext.memberInitializer = !field.isStatic;
				if (!field.isStatic)
					scope.defineReceiver(session.representation.receiverType(declaration.name, substitutions),
						field.span);
				initializer = bodyTyper.typeFieldInitializer(declared, scope, field.type,
					initializerLabel(declaration, declared));
				bodyTyper.leaveBody(initializerContext);
				warnings = initializerContext.warnings;
			}
			fields.push({
				name: field.name,
				metadata: field.metadata,
				type: field.type,
				initializer: initializer,
				inlineValue: field.inlineValue,
				readAccess: field.readAccess,
				writeAccess: field.writeAccess,
				isStatic: field.isStatic,
				isInline: field.isInline,
				isFinal: field.isFinal,
				span: field.span,
				nullSafetyOff: field.nullSafetyOff,
				warnings: warnings
			});
		}
		return fields;
	}

	/**
	 * The owner specialization `request` as the drain types it: its shape (`typeOwnerShape`), made now if this build has not asked
	 * for it, with its fields' initializers and its methods' bodies. Each method is typed in its own `TypingOutput`, so when only
	 * some methods are invalidated, unchanged methods are reused from `previous` along with their outputs.
	 */
	function completeOwner(declaration:AstClass,
			request:compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation,
			previous:Null<RetainedFromPrevious.OwnerSpecialization>,
			previousAliases:Null<Map<String, Array<String>>>):RetainedFromPrevious.OwnerSpecialization {
		var canReuseShape = previousAliases != null && canReuseOwnerShape(declaration, request, previous);
		var shape:TypedClass, fields:Array<TypedField>, shapeOutput:Null<TypingOutput>;
		var prevOutput = previous == null ? null : previous.output;
		if (canReuseShape && previous != null && prevOutput != null && previousAliases != null) {
			requiredTypes().requestOwnerShape(request);
			shape = previous.typed;
			fields = previous.typed.fields;
			shapeOutput = prevOutput;
			session.keepTypingOutput(prevOutput, previousAliases);
		} else {
			var shapeKeyPaths = session.keyPathDefinitionCount(),
				shapeUnit = session.beginUnit();
			try {
				requiredTypes().requestOwnerShape(request);
				var madeShape = requiredTypes().ownerShape(request.name);
				if (madeShape == null)
					throw new InternalError('No shape was made for owner specialization "${request.name}"');
				shape = madeShape;
				fields = completeOwnerFields(declaration, request, shape);
			} catch (error:haxe.Exception) {
				session.endUnit(shapeUnit);
				throw error;
			}
			session.endUnit(shapeUnit);
			session.mergeUnits([shapeUnit]);
			shapeOutput = session.keyPathDefinitionCount() == shapeKeyPaths ? shapeUnit : null;
		}
		var instanceInitializers:Array<TypedField> = [];
		for (field in fields)
			if (!field.isStatic && field.initializer != null)
				instanceInitializers.push(field);
		var prevMethods:Null<SymbolMap<TypedFunction>> = null,
			prevOutputs:Null<SymbolMap<TypingOutput>> = null;
		var prevMethodOutputs = previous == null ? null : previous.methodOutputs;
		var canReuseCtor = canReuseShape;
		var canReuseMethods = previousAliases != null && previous != null && prevMethodOutputs != null
			&& (canReuseShape || compatibleOwnerForMethodReuse(previous.typed, shape));
		if (canReuseMethods && previous != null && prevMethodOutputs != null) {
			if (!canReuseCtor)
				canReuseCtor = sameInstanceInitializers(previous.typed.fields, fields, declaration.name,
					request.name + ".new");
			var methodsMap = new SymbolMap<TypedFunction>(), outputsMap = new SymbolMap<TypingOutput>();
			for (m in previous.typed.methods)
				methodsMap.set(SymbolTable.intern(m.name), m);
			for (entry in prevMethodOutputs)
				outputsMap.set(SymbolTable.intern(entry.name), entry.output);
			prevMethods = methodsMap;
			prevOutputs = outputsMap;
		}
		var typedMethods:Array<TypedFunction> = [],
			methodOutputs:Array<{name:String, output:TypingOutput}> = [],
			allMethodsCacheable = true,
			hasConstructor = false,
			substitutions = request.substitutions,
			onDemand = demandsMembers(declaration);
		for (method in declaration.methods) {
			if (method.isStatic)
				continue;
			var genericDynamic = BodyTyper.isGeneric(method)
				&& DynamicMethods.isDynamic(session, method, declaration.name);
			if ((BodyTyper.isGeneric(method) && !genericDynamic) || method.isExtern == true)
				continue;
			if (method.name == "new")
				hasConstructor = true;
			if (onDemand && !memberWanted(declaration, method, request.name))
				continue;
			var methodName = request.name + "." + method.name,
				methodNameSym = (prevMethods == null
					&& prevOutputs == null) ? SymbolId.NONE : SymbolTable.known(methodName),
				prevMethod = prevMethods == null || methodNameSym.isNone() ? null : prevMethods.get(methodNameSym),
				prevOut = prevOutputs == null || methodNameSym.isNone() ? null : prevOutputs.get(methodNameSym);
			if (prevMethod != null && previousAliases != null
				&& (method.name != "new" || canReuseCtor)
				&& canReuseOwnerMethod(declaration.name, method.name, methodName)
				&& compiler.ir.IrPosition.ofSpan(prevMethod.span) == compiler.ir.IrPosition.ofSpan(method.span)) {
				typedMethods.push(prevMethod);
				keptSpecializationMethods.set(prevMethod.name, true);
				if (prevOut != null) {
					for (index in 0...prevOut.closureConversion.generatedFunctionCount())
						keptSpecializationMethods.set(prevOut.closureConversion.generatedFunction(index).name, true);
					session.keepTypingOutput(prevOut, previousAliases);
					methodOutputs.push({name: prevMethod.name, output: prevOut});
				}
				continue;
			}
			var methodKeyPaths = session.keyPathDefinitionCount(),
				methodUnit = if (scratchOwnerMethodUnit != null) {
					var reused = scratchOwnerMethodUnit;
					scratchOwnerMethodUnit = null;
					session.beginUnitWith(reused);
				} else session.beginUnit(),
					typedMethod:TypedFunction;
			try {
				var physical = genericDynamic ? DynamicMethods.eraseParameters(method, substitutions) : substitutions;
				typedMethod = if (genericDynamic || (declaration.typeParameters.length > 0
					&& request.policies.indexOf(compiler.semantic.GenericSpecializationPolicy.CONSTRAINED) < 0))
					elaboratedMethod(declaration.name, method, physical, request);
				else
					bodyTyper.typeFunction(method, declaration.name, method.isStatic, physical, methodName, null,
						request.name, request.typeArguments);
				if (method.name == "new" && instanceInitializers.length > 0
					&& !compiler.semantic.ImplicitConstructors.isMemberwise(method))
					typedMethod = prependInstanceInitializers(typedMethod, declaration.name, instanceInitializers,
						session.representation.receiverType(declaration.name, substitutions));
			} catch (error:haxe.Exception) {
				session.endUnit(methodUnit);
				throw error;
			}
			session.endUnit(methodUnit);
			typedMethods.push(typedMethod);
			var cacheableMethod = session.keyPathDefinitionCount() == methodKeyPaths;
			if (!cacheableMethod)
				allMethodsCacheable = false;
			if (methodUnit.isEmpty())
				scratchOwnerMethodUnit = methodUnit;
			else {
				session.mergeUnits([methodUnit]);
				if (cacheableMethod)
					methodOutputs.push({name: typedMethod.name, output: methodUnit});
			}
		}
		if (!hasConstructor && instanceInitializers.length > 0) {
			var synthName = request.name + ".new",
				prevSynth = canReuseCtor && prevMethods != null ? prevMethods.get(SymbolTable.intern(synthName)) : null;
			if (prevSynth != null && (invalidatedUnits == null || !invalidatedUnits.exists(synthName))) {
				typedMethods.push(prevSynth);
				keptSpecializationMethods.set(prevSynth.name, true);
			} else {
				var initBody = instanceInitializerBody(instanceInitializers, declaration.name,
					session.representation.receiverType(declaration.name, substitutions));
				typedMethods.push({
					name: synthName,
					role: GenericFunction,
					origin: declaration.name + ".new",
					originKind: compiler.types.TypedAst.FunctionOriginKind.Specialization,
					typeArguments: request.typeArguments,
					owner: declaration.name,
					physicalOwner: request.name,
					isStatic: false,
					isConstructor: true,
					arguments: [],
					result: TVoid,
					body: initBody,
					cells: [],
					cellCaptures: [],
					span: declaration.span,
					warnings: []
				});
			}
		}
		var typed:TypedClass = {
			name: shape.name,
			genericParameters: shape.genericParameters,
			specializationOrigin: shape.specializationOrigin,
			specializationArguments: shape.specializationArguments,
			isValue: shape.isValue,
			isFlat: shape.isFlat,
			isPortable: shape.isPortable,
			isNativeValue: shape.isNativeValue,
			isNullSafe: shape.isNullSafe,
			nativeLayouts: shape.nativeLayouts,
			base: shape.base,
			erasedStorage: shape.erasedStorage,
			interfaces: shape.interfaces,
			fields: fields,
			methods: typedMethods,
			span: shape.span
		};
		var cacheable = shapeOutput != null && allMethodsCacheable;
		return {
			typed: typed,
			output: cacheable ? shapeOutput : null,
			methodOutputs: cacheable ? methodOutputs : null
		};
	}

	/**
	 * What the class `classDecl`, whose fields are typed as `fields`, does not say of its arrays (`TypedErasedStorage`), or null when
	 * it says all; `own` maps its type parameters to themselves. A `final` field is left out: an array in one is checked where it is
	 * read, so that an iterator or a view of an array carries no more than its array.
	 */
	function erasedStorage(classDecl:AstClass, fields:Array<TypedField>,
			own:Map<String, CompilerType>):Null<TypedErasedStorage> {
		var arrays:Array<{field:String, element:CompilerType}> = [],
			baseArguments:Array<CompilerType> = [],
			base = classDecl.base;
		if (classDecl.typeParameters.length > 0)
			for (field in classDecl.fields) {
				if (field.isStatic || field.isFinal)
					continue;
				var typed = Lambda.find(fields, entry -> entry.name == field.name),
					held = typed == null ? null : arrayElement(typed.type);
				if (held == null || !holdsErased(held))
					continue;
				var element = arrayElement(session.declarations.types.fieldType(classDecl.name, field, own));
				if (element != null && !holdsErased(element))
					arrays.push({field: field.name, element: element});
			}
		if (base != null)
			switch session.declarations.resolve(base, classDecl.span, own) {
				case TInstance(NominalKind.Class, _, arguments):
					baseArguments = arguments;
				default:
			}
		return arrays.length == 0 && baseArguments.length == 0 ? null : {
			parameters: classDecl.typeParameters,
			arrays: arrays,
			baseArguments: baseArguments
		};
	}

	/** The element type of the array `type`, or null when it is not one. */
	static function arrayElement(type:CompilerType):Null<CompilerType>
		return switch TypeRelations.abstractRepresentation(type) {
			case TArray(element): element;
			case TNullable(inner): arrayElement(inner);
			default: null;
		};

	/** Whether an element type is held as a `Dynamic`, or as an array of such. */
	static function holdsErased(element:CompilerType):Bool {
		var nested = arrayElement(element);
		return nested != null ? holdsErased(nested) : switch element {
			case TDynamic: true;
			default: compiler.semantic.GenericSpecializationPolicy.isSharedReferenceType(element);
		};
	}

	/**
	 * The name of the class `classDecl` extends, asked for as a generic owner specialization when its base is one (`class
	 * Stream extends Source<Failure>`), so its inherited methods are built at those arguments; null without a base.
	 */
	function requestBaseOwner(classDecl:AstClass, substitutions:Map<String, CompilerType>):Null<String> {
		var parsedBase = classDecl.base;
		if (parsedBase == null)
			return null;
		var baseType = session.declarations.resolve(parsedBase, classDecl.span, substitutions);
		if (session.declarations.isToleratedSupertype(parsedBase, baseType))
			return null;
		var baseSpecialization = session.representation.genericOwner(baseType);
		return baseSpecialization != null ? baseSpecialization.name : BodyTyper.inheritanceName(parsedBase);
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
		var bodies = typeSingleClassBody(classDecl, typed, selected, fieldUnits ?? []);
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

	@:processWide("empty method list, never mutated")
	static final NO_METHODS:Array<AstFunction> = [];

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
			requestedValue = isStruct || hasMetadata(classDecl.metadata, "value"),
			isNativeValue = validateRepresentationMetadata(classDecl.metadata, requestedValue),
			isValue = requestedValue && !isNativeValue;
		validateStructPropertyMetadata(classDecl, isValue, isNativeValue);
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
			validateFiniteValueLayout(classDecl, [], new SymbolMap());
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
			var initializer:Null<TypedBody> = null,
				initializerContextWarnings:Null<Array<compiler.core.Diagnostic>> = null,
				inlineValue:Null<TypedExpression> = null,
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
			validateInterfaceImplementation(classDecl, interfaceInstance, classSemanticSubstitutions, classDecl.span);
		}
		var declaredType = TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), [
			for (parameter in classDecl.typeParameters)
				TTypeParameter(DeclarationId.of(classDecl.name), parameter)
		]);
		validateObservable(classDecl, declaredType, classSemanticSubstitutions, isValue, isNativeValue);
		validateDeclaredConformance(classDecl, declaredType, classSemanticSubstitutions);
		if (specialization == null)
			session.declarations.validateInferredOverrides(classDecl);
		var baseName = requestBaseOwner(classDecl, erasedSubstitutions);
		var safety = session.nullSafety.declarationMode(classDecl.name),
			isNullSafe = safety == Strict || safety == StrictThreaded;
		return {
			name: specialization == null ? classDecl.name : specialization.name,
			genericParameters: specialization == null ? classDecl.typeParameters : [],
			specializationOrigin: specialization == null ? null : specialization.origin,
			specializationArguments: specialization == null ? null : specialization.typeArguments,
			isValue: isValue,
			isFlat: propertyFacts.flat,
			isPortable: propertyFacts.portable,
			isNativeValue: isNativeValue,
			isNullSafe: isNullSafe,
			nativeLayouts: [],
			base: baseName,
			erasedStorage: (isValue
				|| isNativeValue) ? null : erasedStorage(classDecl, fields, classSemanticSubstitutions),
			interfaces: [
				for (interfaceType in classDecl.interfaces)
					if (!StructProperties.isConstraintSyntax(interfaceType)
					&& session.interfaceDecls.exists(BodyTyper.inheritanceName(interfaceType)))
					BodyTyper.inheritanceName(interfaceType)
			],
			fields: fields,
			methods: typeClassMethods(classDecl, fields, selected, deferMethodBodies, erasedSubstitutions,
				specialization),
			span: classDecl.span
		};
	}

	function validateObservable(classDecl:AstClass, declaredType:CompilerType,
			classSemanticSubstitutions:Map<String, CompilerType>, isValue:Bool,
			isNativeValue:Bool):Void {
		if (!DeclaredConformance.has(session, declaredType, StdlibNames.OBSERVABLE))
			return;
		// Observable field access is generated after typing. Its per-object source is
		// therefore an implicit module dependency even when user code imports none of
		// the reactive runtime classes.
		session.runtimeDependencyTracker.record(classDecl.name + ".new", StdlibNames.OBSERVABLE_SOURCE);
		session.runtimeDependencyTracker.record(classDecl.name + ".new", StdlibNames.REACTIVE_RUNTIME);
		if (isValue || isNativeValue)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Observable conformance is only supported on classes with identity: "${classDecl.name}"',
				classDecl.span);
		if (classDecl.base != null) {
			var baseType = session.declarations.resolve(classDecl.base, classDecl.span, classSemanticSubstitutions);
			if (!DeclaredConformance.has(session, baseType, StdlibNames.OBSERVABLE))
				BodyTyper.fail(DiagnosticCode.CONFORMANCE,
					'Observable class "${classDecl.name}" must extend an Observable base class',
					classDecl.span);
		}
		for (field in DiffIntrinsics.storedFields(classDecl))
			DeclaredConformance.requestObservableChange(session,
				session.declarations.types.fieldType(classDecl.name, field, classSemanticSubstitutions), field.span);
	}

	function validateDeclaredConformance(classDecl:AstClass, declaredType:CompilerType,
			classSemanticSubstitutions:Map<String, CompilerType>):Void {
		if (!session.relations.isStruct(declaredType))
			return;
		if (DeclaredConformance.has(session, declaredType, StdlibNames.EQUATABLE)) {
			var hasEquals = false,
				hasHash = false,
				hasCompare = false,
				comparable = DeclaredConformance.has(session, declaredType, StdlibNames.COMPARABLE);
			for (method in classDecl.methods)
				if (method.name == "compare" && comparable) {
					hasCompare = true;
					validateCompareMethod(classDecl.name, comparable, method, declaredType, classSemanticSubstitutions);
				} else if (method.name == "equals") {
					hasEquals = true;
					if (method.isStatic
						|| method.arguments.length != 1
						|| !TypeRelations.equals(session.declarations.resolve(method.arguments[0].type, method.span,
						classSemanticSubstitutions), declaredType)
						|| !TypeRelations.equals(session.declarations.types.resultType(method,
						classSemanticSubstitutions), TBool))
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Method "${classDecl.name}.equals" must have signature equals(other:${classDecl.name}):Bool',
							method.span);
				} else if (method.name == "hash"
					&& DeclaredConformance.has(session, declaredType, StdlibNames.HASHABLE)) {
					hasHash = true;
					if (method.isStatic
						|| method.arguments.length != 0
						|| !TypeRelations.equals(session.declarations.types.resultType(method,
						classSemanticSubstitutions), TInt))
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Method "${classDecl.name}.hash" must have signature hash():Int',
							method.span);
				}
			if (!hasEquals)
				for (entry in DiffIntrinsics.conformanceFields(session, declaredType)) {
					var field = entry.field, fieldType = entry.type;
					if (!DeclaredConformance.supportsEquality(session, fieldType))
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Cannot synthesize Equatable for "${classDecl.name}": field "${field.name}" does not conform to Equatable',
							field.span);
				}
			if (comparable && !hasCompare) {
				if (hasEquals)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Comparable for "${classDecl.name}" with a handwritten equals; provide compare(other:${classDecl.name}):Int',
						classDecl.span);
				for (entry in DiffIntrinsics.conformanceFields(session, declaredType))
					if (!DeclaredConformance.supportsCompare(session, entry.type))
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Cannot synthesize Comparable for "${classDecl.name}": field "${entry.field.name}" does not conform to Comparable',
							entry.field.span);
			}
			if (DeclaredConformance.has(session, declaredType, StdlibNames.HASHABLE) && !hasHash) {
				if (hasEquals)
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Hashable for "${classDecl.name}" with a handwritten equals; provide hash():Int',
						classDecl.span);
				var hashFields = DiffIntrinsics.conformanceFields(session, declaredType);
				for (entry in hashFields) {
					var field = entry.field, fieldType = entry.type;
					if (!DeclaredConformance.supportsHash(session, fieldType))
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Cannot synthesize Hashable for "${classDecl.name}": field "${field.name}" does not conform to Hashable',
							field.span);
				}
			}
		}
	}

	/** A written order: `compare(other:T):Int` on a type that declares `Comparable`. */
	function validateCompareMethod(owner:String, comparable:Bool, method:AstFunction, type:CompilerType,
			substitutions:Map<String, CompilerType>):Void {
		if (!comparable)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE, 'Type "$owner" must declare Comparable to define compare',
				method.span);
		if (method.isStatic
			|| method.arguments.length != 1
			|| (method.typeParameters != null && method.typeParameters.length > 0)
			|| !TypeRelations.equals(session.declarations.resolve(method.arguments[0].type, method.span, substitutions),
			type)
			|| !TypeRelations.equals(session.declarations.types.resultType(method, substitutions), TInt))
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Method "$owner.compare" must have signature compare(other:$owner):Int', method.span);
	}

	function validateEnumInterface(declaration:compiler.syntax.Ast.AstEnum, interfaceType:CompilerType,
			enumSubstitutions:Map<String, CompilerType>):Void {
		var interfaceName = switch interfaceType {
			case TInstance(NominalKind.Interface, name, _): name;
			default:
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'Enum "${declaration.name}" must implement an interface', declaration.span);
				return;
		};
		var contract = session.interfaceDecls.getById(interfaceName.symbol);
		if (contract == null)
			throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
				UnresolvedNameKind.WantedInterface, interfaceName.name,
				declaration.span));
		var interfaceSubstitutions = session.representation.nominalSubstitutions(interfaceType);
		for (base in contract.bases)
			validateEnumInterface(declaration, session.declarations.resolve(base, contract.span,
				interfaceSubstitutions), enumSubstitutions);
		for (method in contract.methods) {
			var implementation:Null<AstFunction> = null;
			if (declaration.methods != null)
				for (candidate in declaration.methods)
					if (candidate.name == method.name)
						implementation = candidate;
			if (implementation == null || implementation.isStatic)
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'Enum "${declaration.name}" does not implement "$interfaceName.${method.name}"',
					declaration.span);
			else {
				var implTypeParams = implementation.typeParameters,
					hasImplTypeParams = if (implTypeParams != null) implTypeParams.length > 0 else false;
				if (hasImplTypeParams
					|| !meetsSignature(implementation, method, enumSubstitutions, interfaceSubstitutions))
					BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Method "${declaration.name}.${method.name}" does not match interface "$interfaceName"',
						implementation.span);
				failKeptBeyond(declaration.name, implementation, interfaceName.name, method);
			}
		}
	}

	/**
	 * Validates each enum's conformances, methods and constants. A program refreshed from one an earlier build typed
	 * (`SemanticProgram.replaceBodies`) validates only the enums it took again and those a selected function is a member of
	 * (`owners`): any other is the declaration validated then, and the declarations it reads are unchanged with it. `--check-reuse`
	 * (`check`) validates those too and requires them to pass.
	 */
	function validateEnums(enums:Array<compiler.syntax.Ast.AstEnum>, replaced:Null<Map<String, Bool>>,
			owners:Map<String, Bool>, check:Bool):Void
		for (declaration in enums)
			if (replaced == null || replaced.exists(declaration.name) || owners.exists(declaration.name))
				validateEnumConformance(declaration);
			else if (check)
				try
					validateEnumConformance(declaration)
				catch (error:CompileError)
					throw new InternalError('--check-reuse: enum "${declaration.name}" is kept as validated, but fails: '
					+ error.diagnostics[0].message);

	/** Equality and hashing are properties of the enum type, not its chosen physical representation. */
	function validateEnumConformance(declaration:compiler.syntax.Ast.AstEnum):Void {
		var substitutions:Map<String, CompilerType> = [];
		for (parameter in declaration.typeParameters)
			substitutions.set(parameter, TTypeParameter(DeclarationId.of(declaration.name), parameter));
		if (declaration.conformances != null)
			for (conformance in declaration.conformances) {
				var resolved = session.declarations.resolve(conformance, declaration.span, substitutions);
				DeclaredConformance.rejectReference(session, "Enum", declaration.name, resolved, declaration.span);
				validateEnumInterface(declaration, resolved, substitutions);
			}
		var type:CompilerType = TInstance(NominalKind.Enum, DeclarationId.of(declaration.name),
			[for (parameter in declaration.typeParameters) substitutions.get(parameter)
			?? TTypeParameter(DeclarationId.of(declaration.name), parameter)]),
			equatable = DeclaredConformance.has(session, type, StdlibNames.EQUATABLE),
			hashable = DeclaredConformance.has(session, type, StdlibNames.HASHABLE),
			comparable = DeclaredConformance.has(session, type, StdlibNames.COMPARABLE),
			hasEquals = false,
			hasHash = false,
			hasCompare = false;
		var hasPayload = false;
		for (constructor in declaration.cases)
			if (constructor.params.length > 0)
				hasPayload = true;
		validateEnumConstants(declaration, substitutions);
		var seenMethods = new SymbolMap<Bool>();
		if (declaration.methods != null)
			for (method in declaration.methods) {
				var methodSym = SymbolTable.intern(method.name);
				if (seenMethods.exists(methodSym))
					BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Duplicate method "${declaration.name}.${method.name}"', method.span);
				seenMethods.set(methodSym, true);
				if (!hasPayload && (method.name == "equals" || method.name == "hash"))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Nullary enum "${declaration.name}" uses tag equality and cannot override equals or hash',
						method.span);
				for (constructor in declaration.cases)
					if (constructor.name == method.name)
						BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
							'Enum "${declaration.name}" declares both a case and a method named "${method.name}"',
							method.span);
				if (method.name == "compare" && comparable) {
					hasCompare = true;
					validateCompareMethod(declaration.name, comparable, method, type, substitutions);
					continue;
				}
				if (method.name != "equals" && method.name != "hash")
					continue;
				if (method.name == "equals") {
					hasEquals = true;
					if (!equatable)
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Enum "${declaration.name}" must declare Equatable to define equals',
							method.span);
					if (method.isStatic
						|| method.arguments.length != 1
						|| (method.typeParameters != null && method.typeParameters.length > 0)
						|| !TypeRelations.equals(session.declarations.resolve(method.arguments[0].type, method.span,
						substitutions), type)
						|| !TypeRelations.equals(session.declarations.types.resultType(method, substitutions),
						TBool))
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Method "${declaration.name}.equals" must have signature equals(other:${declaration.name}):Bool',
							method.span);
				} else {
					hasHash = true;
					if (!hashable)
						BodyTyper.fail(DiagnosticCode.CONFORMANCE,
							'Enum "${declaration.name}" must declare Hashable to define hash', method.span);
					if (method.isStatic
						|| method.arguments.length != 0
						|| (method.typeParameters != null && method.typeParameters.length > 0)
						|| !TypeRelations.equals(session.declarations.types.resultType(method, substitutions),
						TInt))
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Method "${declaration.name}.hash" must have signature hash():Int',
							method.span);
				}
			}
		if (hashable && hasEquals && !hasHash)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Cannot synthesize Hashable for "${declaration.name}" with a handwritten equals; provide hash():Int',
				declaration.span);
		if (comparable && hasEquals && !hasCompare)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Cannot synthesize Comparable for "${declaration.name}" with a handwritten equals; provide compare(other:${declaration.name}):Int',
				declaration.span);
		if (!equatable)
			return;
		for (constructor in declaration.cases)
			for (parameter in constructor.params) {
				var fieldType = session.representation.enumParameterType(declaration.typeParameters, parameter, type),
					field = parameter.name == null ? "payload" : parameter.name;
				if (!hasEquals && !DeclaredConformance.supportsEquality(session, fieldType))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Equatable for "${declaration.name}": ${constructor.name}.$field does not conform to Equatable',
						parameter.span);
				if (hashable && !hasHash && !DeclaredConformance.supportsHash(session, fieldType))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Hashable for "${declaration.name}": ${constructor.name}.$field does not conform to Hashable',
						parameter.span);
				if (comparable && !hasCompare && !VoidArguments.isVoid(fieldType)
					&& !DeclaredConformance.supportsCompare(session, fieldType))
					BodyTyper.fail(DiagnosticCode.CONFORMANCE,
						'Cannot synthesize Comparable for "${declaration.name}": ${constructor.name}.$field does not conform to Comparable',
						parameter.span);
			}
	}

	/**
	 * An enum's per-case constants (docs/design/ENUM_MEMBERS.md): each has a name of its own and a constant type, and each case
	 * gives each a compile-time constant once, unless the constant has a default.
	 */
	function validateEnumConstants(declaration:compiler.syntax.Ast.AstEnum,
			substitutions:Map<String, CompilerType>):Void {
		var constants = declaration.constants ?? [], owner = declaration.name, declared = new SymbolMap<CompilerType>();
		var statics = session.classDecls.get(compiler.semantic.TypeStatics.storageName(owner));
		for (constant in constants) {
			var constSym = SymbolTable.intern(constant.name);
			if (declared.exists(constSym))
				BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
					'Duplicate per-case constant "$owner.${constant.name}"',
					constant.span);
			for (constructor in declaration.cases)
				if (constructor.name == constant.name)
					BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
						'Enum "$owner" declares both a case and a per-case constant named "${constant.name}"',
						constant.span);
			for (method in declaration.methods ?? [])
				if (method.name == constant.name)
					BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
						'Enum "$owner" declares both a method and a per-case constant named "${constant.name}"',
						constant.span);
			if (statics != null)
				for (field in statics.fields)
					if (field.name == constant.name)
						BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
							'Enum "$owner" declares both a static and a per-case constant named "${constant.name}"',
							constant.span);
			var type = session.declarations.resolve(constant.type, constant.span, substitutions);
			if (!constantType(type))
				BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Per-case constant "$owner.${constant.name}" must be Int, Float, Bool, String, an enum without payloads, or Null of one',
					constant.span);
			declared.set(constSym, type);
			if (constant.defaultValue != null)
				requireConstantValue(owner, constant.name, constant.defaultValue, type);
		}
		for (constructor in declaration.cases) {
			var given = new SymbolMap<Bool>();
			for (value in constructor.constants ?? []) {
				var valueSym = SymbolTable.known(value.name),
					type = valueSym.isNone() ? null : declared.get(valueSym);
				if (type == null)
					BodyTyper.fail(DiagnosticCode.NAME_OR_MEMBER,
						'Enum "$owner" declares no per-case constant "${value.name}"', value.span);
				else {
					if (given.exists(valueSym))
						BodyTyper.fail(DiagnosticCode.DECLARATION_CONFLICT,
							'Case "$owner.${constructor.name}" sets "${value.name}" twice', value.span);
					given.set(valueSym, true);
					requireConstantValue(owner, value.name, value.value, type);
				}
			}
			for (constant in constants) {
				var constSym = SymbolTable.known(constant.name);
				if (constant.defaultValue == null && (constSym.isNone() || !given.exists(constSym)))
					BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'Case "$owner.${constructor.name}" must set per-case constant "${constant.name}"',
						constructor.span);
			}
		}
	}

	/** Whether a per-case constant may have `type`: a value that is the same for every use of the case. */
	function constantType(type:CompilerType):Bool {
		return switch type {
			case TInt, TFloat, TBool, TString: true;
			case TNullable(element): constantType(element);
			case TInstance(NominalKind.Enum, name, _):
				var enumDecl = session.enumDecls.getById(name.symbol);
				enumDecl != null && !Lambda.exists(enumDecl.cases, constructor -> constructor.params.length > 0);
			default: false;
		};
	}

	/**
	 * Requires that `value` is a compile-time constant of `type`: a literal, null for a nullable constant, a case of the enum
	 * it holds, or an operator over constants. Its type is checked where the getter types it.
	 */
	function requireConstantValue(owner:String, constant:String, value:compiler.syntax.Ast.AstExpression,
			type:CompilerType):Void {
		var nullable = type.match(TNullable(_)),
			element = switch type {
				case TNullable(inner): inner;
				default: type;
			};
		var span = compiler.syntax.Parser.expressionSpan(value);
		if (!constantExpression(value, element, nullable))
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Per-case constant "$owner.$constant" needs a compile-time constant value', span);
		// The value's type, said of the constant rather than of the getter that returns it.
		var given = constantValueType(value);
		if (given != null && !TypeRelations.equals(given, element) && !(given.match(TInt) && element.match(TFloat))
			&& !(given.match(TNull) && nullable))
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Per-case constant "$owner.$constant" is ${compiler.semantic.SemanticSignature.display(element)}, not '
				+ compiler.semantic.SemanticSignature.display(given), span);
	}

	/** The type of a constant value, or null for a case of an enum (checked by `constantExpression`). */
	function constantValueType(value:compiler.syntax.Ast.AstExpression):Null<CompilerType> {
		return switch value {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _): TInt;
			case FloatLiteral(_, _): TFloat;
			case StringLiteral(_, _): TString;
			case BoolLiteral(_, _): TBool;
			case NullLiteral(_): TNull;
			case Not(_, _), And(_, _, _), Or(_, _, _): TBool;
			case Negate(inner, _): constantValueType(inner);
			case Add(left, right, _):
				var l = constantValueType(left), r = constantValueType(right);
				(l != null && l.match(TString)) || (r != null && r.match(TString)) ? TString : numeric(l, r);
			case Sub(left, right, _), Mul(left, right, _), Mod(left, right, _):
				numeric(constantValueType(left), constantValueType(right));
			case Div(_, _, _): TFloat;
			case BitAnd(_, _, _), BitOr(_, _, _), BitXor(_, _, _), ShiftLeft(_, _, _), ShiftRight(_, _, _),
				UnsignedShiftRight(_, _, _): TInt;
			default: null;
		};
	}

	static function numeric(left:Null<CompilerType>, right:Null<CompilerType>):Null<CompilerType>
		return (left != null && left.match(TFloat)) || (right != null && right.match(TFloat)) ? TFloat : left;

	function constantExpression(value:compiler.syntax.Ast.AstExpression, type:CompilerType, nullable:Bool):Bool {
		return switch value {
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), FloatLiteral(_, _), StringLiteral(_, _),
				BoolLiteral(_, _): true;
			case NullLiteral(_): nullable;
			case Negate(inner, _), Not(inner, _): constantExpression(inner, type, false);
			case Add(left, right, _), Sub(left, right, _), Mul(left, right, _), Div(left, right, _),
				Mod(left, right, _),
				BitAnd(left, right, _), BitOr(left, right, _), BitXor(left, right, _), ShiftLeft(left, right, _),
				ShiftRight(left, right, _), UnsignedShiftRight(left, right, _), And(left, right, _), Or(left, right, _):
				constantExpression(left, type, false) && constantExpression(right, type, false);
			case Variable(name, _):
				switch type {
					case TInstance(NominalKind.Enum, enumName, _):
						var caseName = name.indexOf(".") < 0 ? name : name.substr(name.lastIndexOf(".") + 1),
							enumDecl = session.enumDecls.getById(enumName.symbol);
						enumDecl != null && Lambda.exists(enumDecl.cases, constructor -> constructor.name == caseName);
					default: false;
				}
			case Member(Variable(prefix, span), name, _):
				constantExpression(Variable(prefix + "." + name, span), type, false);
			default: false;
		};
	}

	/** A nullable value still contains its payload inline, so it cannot break a by-value cycle. */
	function validateFiniteValueLayout(declaration:AstClass, visiting:Array<String>, complete:SymbolMap<Bool>):Void {
		var cycle = visiting.indexOf(declaration.name);
		if (cycle >= 0)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Value layout contains a by-value cycle: ${visiting.slice(cycle).concat([declaration.name]).join(" -> ")}',
				declaration.span);
		var declSym = SymbolTable.intern(declaration.name);
		if (complete.exists(declSym))
			return;
		var path = visiting.concat([declaration.name]),
			// A generic struct's fields may be of its own type parameters, which hold references here (no by-value cycle).
			own = BodyTyper.declarationTypeSubstitutions(declaration.name, declaration.typeParameters);
		for (field in declaration.fields) {
			if (field.isStatic || !DiffIntrinsics.hasStoredField(field))
				continue;
			var type = session.declarations.types.fieldType(declaration.name, field, own);
			validateFiniteValueField(type, path, complete);
		}
		complete.set(declSym, true);
	}

	function validateFiniteValueField(type:CompilerType, visiting:Array<String>, complete:SymbolMap<Bool>):Void {
		switch type {
			case TNullable(element):
				validateFiniteValueField(element, visiting, complete);
			case TAbstract(_, _, representation):
				validateFiniteValueField(representation, visiting, complete);
			case TInstance(NominalKind.Class, name, _) if (session.relations.isValueClass(type)):
				var nested = session.declarations.classes.getById(name.symbol);
				if (nested != null)
					validateFiniteValueLayout(nested, visiting, complete);
			default:
		}
	}

	/** The indices `0...count` in the order units are typed: declaration order, or reversed. */
	function typingOrder(count:Int):Array<Int> {
		var order = [for (index in 0...count) index];
		if (reverseTypingOrder)
			order.reverse();
		return order;
	}

	/**
	 * The declared classes with their fields and initializers typed and their method bodies deferred, in declaration order.
	 * Each field initializer is a unit (`UnitKind.Initializer`), and so is the rest of each class; their outputs are merged into the
	 * program's once all are typed, each class's initializers first.
	 */
	function typeDeclaredClasses(declarations:Array<AstClass>, selected:Null<Map<String, Bool>>):Array<TypedClass> {
		var typed:Array<Null<TypedClass>> = [for (_ in declarations) null],
			units:Array<Array<TypingOutput>> = [for (_ in declarations) []];
		for (index in typingOrder(declarations.length)) {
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

	/** The label of `field`'s initializer in an error that its value does not fit the field. */
	static function initializerLabel(classDecl:AstClass, field:compiler.syntax.Ast.AstField):String
		return field.isStatic
			? 'static field "${classDecl.name}.${field.name}"' : 'field "${classDecl.name}.${field.name}"';

	function requiredTypes():DeclarationTypeTable {
		var types = session.types;
		if (types == null)
			throw new InternalError("Field initializers are typed after the program is bound");
		return types;
	}

	public function typeFieldInitializer(classDecl:AstClass, field:compiler.syntax.Ast.AstField,
			type:Null<CompilerType>,
			provisional:(CompilerType) -> Void):{
				initializer:TypedBody,
				warnings:Array<compiler.core.Diagnostic>,
				type:CompilerType
			} {
		var substitutions = session.representation.erasedNominalSubstitutions(classDecl.name);
		if (!field.isStatic && classDecl.typeParameters.length > 0) {
			var typed = elaboratedInitializer(classDecl, field, UnitKind.initializer(classDecl.name, field.name),
				substitutions, type == null ? null : session.declarations.types.fieldType(classDecl.name, field,
				BodyTyper.declarationTypeSubstitutions(classDecl.name, classDecl.typeParameters)), provisional);
			// An annotated field's type is the one the class gives it; an unannotated one's is its initializer's, in the
			// class's own parameters, as Haxe types it.
			return {initializer: typed.initializer, warnings: typed.warnings, type: type == null ? typed.type : type};
		}
		var context = bodyTyper.enterBody(UnitKind.initializer(classDecl.name, field.name), substitutions,
			classDecl.name),
			scope = new Scope();
		context.memberInitializer = !field.isStatic;
		if (field.initializer == null)
			throw new InternalError('Field "${classDecl.name}.${field.name}" has no initializer');
		if (!field.isStatic)
			scope.defineReceiver(session.representation.receiverType(classDecl.name, substitutions), field.span);
		var initializer = type == null ? bodyTyper.typeInferredFieldInitializer(field, scope, classDecl.name,
			provisional) : bodyTyper.typeFieldInitializer(field, scope, type, initializerLabel(classDecl, field));
		bodyTyper.leaveBody(context);
		return {
			initializer: initializer,
			warnings: context.warnings,
			type: type == null ? TypedBody.initializerType(initializer) : type
		};
	}

	/**
	 * The initializer of instance field `field` of generic class `classDecl`, unit `unit`, made into the code of `representation`:
	 * typed with the class's type parameters as themselves, as its methods are, then elaborated (ADR 0032). `type` is the field's
	 * type in those parameters, null for an unannotated field, whose type is then the initializer's. A structure that mentions a
	 * type parameter cannot be inferred so: the field needs an annotation.
	 */
	function elaboratedInitializer(classDecl:AstClass, field:compiler.syntax.Ast.AstField, unit:String,
			representation:Map<String, CompilerType>, type:Null<CompilerType>, provisional:(CompilerType) -> Void):{
				initializer:TypedBody,
				warnings:Array<compiler.core.Diagnostic>,
				type:CompilerType
			} {
		if (field.initializer == null)
			throw new InternalError('Field "${classDecl.name}.${field.name}" has no initializer');
		var own = BodyTyper.declarationTypeSubstitutions(classDecl.name, classDecl.typeParameters),
			elaboration = new GenericElaboration([classDecl.name], representation, bodyTyper),
			mark = session.closureConversion.mark(),
			usesMark = session.output.parameterUseCount(),
			context = bodyTyper.enterBody(unit, own, classDecl.name),
			scope = new Scope();
		context.memberInitializer = true;
		scope.defineReceiver(session.representation.receiverType(classDecl.name, own), field.span);
		var initializer = type == null ? bodyTyper.typeInferredFieldInitializer(field, scope, classDecl.name,
			provisional) : bodyTyper.typeFieldInitializer(field, scope, type, initializerLabel(classDecl, field)),
			initType = TypedBody.initializerType(initializer);
		if (type == null && structureMentionsParameter(initType))
			BodyTyper.fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				'Cannot infer the type of field "${classDecl.name}.${field.name}" in generic class "${classDecl.name}" from its initializer; annotate it',
				field.span);
		var elaborated = elaboration.mapTypedBody(initializer);
		session.closureConversion.mapTypesSince(mark, elaboration);
		session.elaborateParameterUses(usesMark, elaboration.type);
		bodyTyper.leaveBody(context);
		return {initializer: elaborated, warnings: context.warnings, type: initType};
	}

	/** Whether `type` has a structure that mentions a type parameter, which `DeclarationTypeTable.substitute` does not reach. */
	function structureMentionsParameter(type:CompilerType):Bool
		return switch type {
			case TNullable(element), TArray(element), TIterator(element): structureMentionsParameter(element);
			case TMap(key, value),
				TKeyPath(key, value, _): structureMentionsParameter(key) || structureMentionsParameter(value);
			case TFunction(arguments, result, _):
				structureMentionsParameter(result) || Lambda.exists(arguments, structureMentionsParameter);
			case TInstance(_, _, arguments): Lambda.exists(arguments, structureMentionsParameter);
			case TAbstract(_, arguments, representation):
				Lambda.exists(arguments, structureMentionsParameter) || structureMentionsParameter(representation);
			case TAnonymous(_, _): session.representation.containsTypeParameter(type, []);
			default: false;
		};

	public function inlineFieldType(classDecl:AstClass, field:compiler.syntax.Ast.AstField):CompilerType {
		var resolved = bodyTyper.resolveInlineConstant(classDecl.name, field.name, field.span);
		if (resolved == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.ASSIGNMENT_OR_BINDING,
				'Unable to resolve inline constant "${classDecl.name}.${field.name}"', field.span));
		return resolved.value.type;
	}

	/**
	 * Whether `method` of declared class `classDecl` is typed in its own slot of `typeClassMethods`, with its signature as it is: not
	 * when the class or the method is generic (the slot's body is typed erased, or per specialization) or the class is extern.
	 */
	function hasOwnSlot(classDecl:AstClass, method:AstFunction):Bool
		return classDecl.isExtern != true
			&& externTyper.nativeLibrary(classDecl.name, classDecl.metadata) == null
			&& classDecl.typeParameters.length == 0
			&& !BodyTyper.isGeneric(method);

	public function typeInferredFunction(fn:AstFunction, key:String,
			inference:DeclarationTypeTable.FunctionInference):DeclarationTypeTable.InferredFunction {
		var declared = session.signatures.get(key);
		if (declared != null)
			fn = declared;
		var selected = selectedBodies == null || selectedBodies.exists(key),
			info = session.methodInfoOf(key);
		if (info == null) {
			if (selected && fn.isExtern != true && !BodyTyper.isGeneric(fn))
				return {
					typed: bodyTyper.typeFunction(fn, null, false, null, null, null, null, null, inference),
					kept: true
				};
			return signatureOnly(key,
				() -> bodyTyper.typeFunction(fn, null, false, BodyTyper.ownSubstitutions(key, [], key, fn), null,
				null, null, null, inference));
		}
		var owner = info.owner, classDecl = session.classDecls.get(owner);
		if (classDecl != null) {
			if (selected && hasOwnSlot(classDecl, fn))
				return {
					typed: bodyTyper.typeFunction(fn, owner, fn.isStatic,
						session.representation.erasedNominalSubstitutions(owner), null, null, null, null, inference),
					kept: true
				};
			return signatureOnly(key, () -> bodyTyper.typeFunction(fn, owner, fn.isStatic,
				BodyTyper.ownSubstitutions(owner, classDecl.typeParameters, key, fn), null, null, null, null,
				inference));
		}
		var abstractDecl = session.declarations.abstracts.get(owner);
		if (abstractDecl == null)
			throw new InternalError('Unannotated function "$key" has no declaration the typer can type');
		var isConstructor = fn.name == "new";
		if (selected && abstractDecl.isExtern != true && fn.isStatic && !isConstructor && !BodyTyper.isGeneric(fn))
			return {
				typed: bodyTyper.typeFunction(fn, owner, true, null, null, null, null, null, inference),
				kept: true
			};
		// An abstract's constructor is typed as each construction inlines it: as a function that returns the representation
		// `this` is assigned (`AbstractConstructorNormalizer`).
		if (isConstructor)
			fn = session.constructorFunction(fn, abstractDecl.underlying);
		return signatureOnly(key, () -> typeAbstractBodyUnspecialized(abstractDecl, fn, key, inference));
	}

	/**
	 * Types the body of `fn`, an instance method of `abstractDecl` or its constructor (normalized), whose code is typed per call,
	 * with its own and the abstract's type parameters as themselves, the way Haxe types every member once.
	 */
	function typeAbstractBodyUnspecialized(abstractDecl:compiler.syntax.Ast.AstAbstract, fn:AstFunction, key:String,
			?inference:DeclarationTypeTable.FunctionInference):TypedFunction {
		// The signature table's abstract method has the abstract's type parameters among its own.
		var owner = abstractDecl.name,
			substitutions = BodyTyper.ownSubstitutions(owner, [], key, fn),
			receiver = fn.isStatic || fn.name == "new" ? null : TAbstract(DeclarationId.of(owner), [
				for (parameter in abstractDecl.typeParameters)
					BodyTyper.requiredMapValue(substitutions, parameter)
			], session.representation.semanticType(abstractDecl.underlying, abstractDecl.span, substitutions));
		return bodyTyper.typeFunction(fn, owner, true, substitutions, null, receiver, null, null, inference);
	}

	/**
	 * Checks the body of an abstract's instance method or constructor, whose code is made per call (specialized), so an error in
	 * one nothing calls is reported as Haxe reports it. A member of a non-generic abstract is typed once, as the one specialization
	 * every call makes (`GenericInstantiation.typeMemberBody`), merged only if something calls it. Any other is checked by its body
	 * typed once, which each call's specialization is made from (`checkGenericBody`).
	 */
	function checkAbstractMember(abstractDecl:compiler.syntax.Ast.AstAbstract, fn:AstFunction, key:String):Void {
		if (requiredTypes().isInferred(fn)) {
			// An unannotated member's body is typed for its signature, which records its error.
			requiredTypes().resultType(fn);
			return;
		}
		// A constructor is typed as each construction types it (`ConstructionCalls.typeAbstractConstruction`).
		var isConstructor = fn.name == "new",
			body = isConstructor ? session.constructorFunction(fn, abstractDecl.underlying) : fn;
		function reword(error:CompileError):CompileError
			return isConstructor ? AbstractConstructorNormalizer.constructorError(error, key) : error;
		// A member of a non-generic abstract has one body, which every call specializes to: it is typed once, as that body.
		if (abstractDecl.typeParameters.length == 0 && !BodyTyper.isGeneric(fn)) {
			var mark = session.checkpoint();
			try {
				bodyTyper.genericInstantiation.typeMemberBody(key, body, abstractDecl.name, !isConstructor);
			} catch (error:CompileError) {
				session.recover(mark, reword(error));
			}
			return;
		}
		checkGenericBody(key, body, abstractDecl.name, true, !isConstructor, true, isConstructor ? reword : null);
	}

	/**
	 * Checks the body of `fn` (`key`, a member of `owner` if not null), whose code is made per representation from its body typed
	 * once (`GenericInstantiation.genericBody`, with `isStatic` and `receiver` as its representations take them): that typing is
	 * its check, so an error in a body nothing calls is reported as Haxe reports it. With `checksOnce`, what is checked once per
	 * source is checked too (`GenericBody.check`), as no function made from it is the declaration itself. What the body read is
	 * recorded as a unit typed for its errors alone (`TypingSession.recordCheckUnit`), and the editor keeps the body
	 * (`TypingSession.keepChecked`). An error is recorded, passed through `reword` when given, and typing goes on.
	 */
	function checkGenericBody(key:String, fn:AstFunction, owner:Null<String>, isStatic:Bool, receiver:Bool,
			checksOnce:Bool,
			?reword:(CompileError) -> CompileError):Void {
		if (requiredTypes().isInferred(fn)) {
			// An unannotated function's body is typed for its signature, which records its error.
			requiredTypes().resultType(fn);
			return;
		}
		var mark = session.checkpoint();
		try {
			var body = bodyTyper.genericInstantiation.genericBody(fn, owner, isStatic, receiver);
			session.recordCheckUnit(key, body.reads);
			body.requireTyped();
			if (checksOnce)
				body.check(bodyTyper, session);
			var output = body.output;
			if ((session.keepsCheckedBodies || session.recordsUnitLintFacts) && output != null)
				session.keepChecked(key, Class, bodyTyper.checkedFunction(body), output);
		} catch (error:CompileError) {
			session.recover(mark, reword == null ? error : reword(error));
		}
	}

	/**
	 * Types a body no code is made from for its errors alone (`TypingSession.typeCheckUnit`): its unit is dropped but for what the
	 * editor keeps (`TypingSession.keepChecked`), and an error is recorded and typing goes on.
	 */
	function checkBody(key:String, type:() -> TypedFunction):Void {
		var mark = session.checkpoint();
		try {
			var checked = session.typeCheckUnit(key, () -> signatureOnly(key, type).typed);
			session.keepChecked(key, Class, checked.typed, checked.output);
		} catch (error:CompileError) {
			session.recover(mark, error);
		}
	}

	/**
	 * Checks each of `defaults` in its interface's own terms (ADR 0007 section 10): `this` is the interface, and its type
	 * parameters stand for themselves, so a default may use what the interface declares and nothing a class adds. A default is
	 * typed for its errors alone (`TypingSession.typeCheckUnit`), as no code is made from it: each class's copy is its code
	 * (`compiler.semantic.InterfaceDefaults`). A default that fails is reported in the interface's terms, in place of what its
	 * copies report at the same places in the classes' terms. One that typed is kept for the editor (`TypingSession.keepChecked`).
	 */
	function checkDefaults(defaults:Array<SelectedDefault>):Void
		for (selected in defaults) {
			var contract = selected.contract,
				method = selected.method,
				key = contract.name + "." + method.name,
				mark = session.checkpoint();
			try {
				var checked = session.typeCheckUnit(key, () -> signatureOnly(key, () -> bodyTyper.typeFunction(method,
					contract.name, false,
					BodyTyper.ownSubstitutions(contract.name, contract.typeParameters, key, method))).typed);
				session.keepChecked(key, Interface, checked.typed, checked.output);
			} catch (error:CompileError) {
				session.dropRecoveredWithin(method.span);
				session.recover(mark, error);
			}
		}

	/**
	 * Checks the body of each function bound to a native by `@:hlNative` (`AstFunctions.bindingNative`): Haxe types it, though
	 * HashLink calls the native, so its errors are reported here and the native is the function's code.
	 */
	function checkNativeBoundBodies(program:compiler.syntax.Ast.AstProgram, selected:Null<Map<String, Bool>>,
			selectedOwners:Null<Map<String, Bool>>):Void {
		// Only an extern with a body is a candidate, so a member's key is made for those alone.
		function boundNative(fn:AstFunction):Bool
			return fn.isExtern == true && !fn.body.isEmpty() && AstFunctions.hasMetadata(fn, "hlNative");
		function selectedKey(key:String):Bool {
			var sel = selected;
			return sel == null || sel.exists(key);
		}
		for (fn in program.functions)
			if (boundNative(fn) && selectedKey(fn.name))
				checkBody(fn.name, () -> bodyTyper.typeFunction(AstFunctions.withBody(fn)));
		for (classDecl in program.classes) {
			if (selectedOwners != null && !selectedOwners.exists(classDecl.name))
				continue;
			for (method in classDecl.methods) {
				if (!method.isStatic || !boundNative(method))
					continue;
				var key = classDecl.name + "." + method.name;
				if (selectedKey(key))
					checkBody(key, () -> bodyTyper.typeFunction(AstFunctions.withBody(method), classDecl.name, true));
			}
		}
		for (abstractDecl in program.abstracts) {
			if (selectedOwners != null && !selectedOwners.exists(abstractDecl.name))
				continue;
			for (method in abstractDecl.methods) {
				if (!boundNative(method))
					continue;
				var key = abstractDecl.name + "." + method.name;
				if (selectedKey(key))
					checkBody(key, () -> method.isStatic ? bodyTyper.typeFunction(AstFunctions.withBody(method),
						abstractDecl.name, true) : typeAbstractBodyUnspecialized(abstractDecl,
						AstFunctions.withBody(method), key));
			}
		}
	}

	/**
	 * Checks each enum method by its body typed once, with its enum's type parameters and its own as themselves, which its code for
	 * each enum instance a call asks for is made from (`EnumConformanceMethods`): without it a method nothing calls was never typed,
	 * and an error some instances hide (a `T` used as a `String`, fine in an `Opt<String>`) was never reported (ADR 0032).
	 */
	function checkEnumMethods(enums:Array<compiler.syntax.Ast.AstEnum>, selected:Null<Map<String, Bool>>,
			selectedOwners:Null<Map<String, Bool>>):Void
		for (index in typingOrder(enums.length)) {
			var declaration = enums[index];
			if (declaration.methods == null || (selectedOwners != null && !selectedOwners.exists(declaration.name)))
				continue;
			for (method in declaration.methods) {
				var key = declaration.name + "." + method.name;
				// Every function made from it is an instance's, which checks nothing once per source.
				if (method.isExtern != true && (selected == null || selected.exists(key)))
					checkGenericBody(key, method, declaration.name, true, method.isStatic != true, false);
			}
		}

	/**
	 * Types an unannotated function's body for its signature alone, in a unit the table drops: it is not the function's code, so it
	 * does not count as a unit this build typed.
	 */
	function signatureOnly(key:String, type:() -> TypedFunction):DeclarationTypeTable.InferredFunction {
		var typedUnits = session.programOutput.records.typedUnits, wasTyped = typedUnits.exists(key);
		var typed = type();
		if (!wasTyped)
			typedUnits.remove(key);
		return {typed: typed, kept: false};
	}

	function typeModuleFunctions(functions:Array<AstFunction>, selected:Null<Map<String, Bool>>,
			units:Array<TypingOutput>):Array<TypedFunction> {
		var typed:Array<Null<TypedFunction>> = [for (_ in functions) null],
			outputs:Array<Null<TypingOutput>> = [for (_ in functions) null];
		for (index in typingOrder(functions.length)) {
			var fn = functions[index];
			if (fn.isExtern != true && BodyTyper.isGeneric(fn) && (selected == null || selected.exists(fn.name))) {
				checkGenericBody(fn.name, fn, null, true, false, true);
				continue;
			}
			if (fn.isExtern != true && !BodyTyper.isGeneric(fn) && (selected == null || selected.exists(fn.name))) {
				// An unannotated function is typed in its own unit when its signature is first needed, and kept for here.
				if (requiredTypes().isInferred(fn)) {
					var unit = requiredTypes().functionUnit(fn);
					if (unit != null) {
						typed[index] = unit.typed;
						outputs[index] = unit.output;
					}
					continue;
				}
				// A body that fails is left out, with its output: its error is recorded and the next body is typed.
				var mark = session.checkpoint(), unit = session.beginUnit();
				try {
					typed[index] = bodyTyper.typeFunction(fn);
					session.endUnit(unit);
					outputs[index] = unit;
				} catch (error:CompileError) {
					session.recover(mark, error);
				}
			}
		}
		for (unit in outputs)
			if (unit != null)
				units.push(unit);
		return [for (fn in typed) if (fn != null) fn];
	}

	/** `selectedOwners` are the declarations `selected`'s functions are members of (`ProgramTyperReuse.selectedOwners`). */
	function typeAbstractFunctions(abstracts:Array<compiler.syntax.Ast.AstAbstract>, selected:Null<Map<String, Bool>>,
			selectedOwners:Null<Map<String, Bool>>, units:Array<TypingOutput>):Array<TypedFunction> {
		var methods:Array<{owner:String, signature:AstFunction}> = [],
			unspecialized:Array<{owner:compiler.syntax.Ast.AstAbstract, signature:AstFunction, name:String}> = [],
			generic:Array<{owner:String, signature:AstFunction, name:String}> = [];
		for (abstractDecl in abstracts) {
			if (selectedOwners != null && !selectedOwners.exists(abstractDecl.name))
				continue;
			for (method in abstractDecl.methods) {
				var name = abstractDecl.name + "." + method.name;
				if (abstractDecl.isExtern == true || method.isExtern == true
					|| (selected != null && !selected.exists(name)))
					continue;
				var signature = session.signatures.required(name);
				if (method.isStatic && (!BodyTyper.isGeneric(signature) || signature.isDynamic == true))
					methods.push({owner: abstractDecl.name, signature: signature});
				else if (method.isStatic)
					generic.push({owner: abstractDecl.name, signature: signature, name: name});
				else
					unspecialized.push({owner: abstractDecl, signature: signature, name: name});
			}
		}
		var typed:Array<Null<TypedFunction>> = [for (_ in methods) null],
			outputs:Array<Null<TypingOutput>> = [for (_ in methods) null];
		for (index in typingOrder(methods.length)) {
			if (!BodyTyper.isGeneric(methods[index].signature)
				&& requiredTypes().isInferred(methods[index].signature)) {
				var unit = requiredTypes().functionUnit(methods[index].signature);
				if (unit != null) {
					typed[index] = unit.typed;
					outputs[index] = unit.output;
				}
				continue;
			}
			var mark = session.checkpoint(), unit = session.beginUnit();
			try {
				var entry = methods[index];
				typed[index] = BodyTyper.isGeneric(entry.signature)
					? elaboratedMethod(entry.owner, entry.signature,
					DynamicMethods.eraseParameters(entry.signature, []),
					null)
					: bodyTyper.typeFunction(entry.signature, entry.owner, true);
				session.endUnit(unit);
				outputs[index] = unit;
			} catch (error:CompileError) {
				session.recover(mark, error);
			}
		}
		for (index in typingOrder(unspecialized.length))
			checkAbstractMember(unspecialized[index].owner, unspecialized[index].signature, unspecialized[index].name);
		for (index in typingOrder(generic.length))
			checkGenericBody(generic[index].name, generic[index].signature, generic[index].owner, true, false, true);
		for (unit in outputs)
			if (unit != null)
				units.push(unit);
		return [for (fn in typed) if (fn != null) fn];
	}

	function preForceInferredDeclarations(program:compiler.syntax.Ast.AstProgram,
			selected:Null<Map<String, Bool>>):Void {
		var types = requiredTypes();
		for (classDecl in program.classes) {
			if (classDecl.isExtern == true || classDecl.typeParameters.length > 0)
				continue;
			for (field in classDecl.fields)
				if (field.isInline && field.type == null && field.initializer != null)
					types.fieldType(classDecl.name, field);
			for (method in classDecl.methods)
				if (method.isExtern != true && !BodyTyper.isGeneric(method) && types.isInferred(method)) {
					var key = classDecl.name + "." + method.name;
					if ((selected == null || selected.exists(key)) && hasOwnSlot(classDecl, method))
						types.functionUnit(method);
					else {
						types.resultType(method);
						types.argumentTypes(method);
					}
				}
		}
		for (fn in program.functions)
			if (fn.isExtern != true && !BodyTyper.isGeneric(fn) && types.isInferred(fn)) {
				if (selected == null || selected.exists(fn.name))
					types.functionUnit(fn);
				else {
					types.resultType(fn);
					types.argumentTypes(fn);
				}
			}
		for (abstractDecl in program.abstracts)
			for (method in abstractDecl.methods)
				if (method.isExtern != true && types.isInferred(method)) {
					var key = abstractDecl.name + "." + method.name;
					if ((selected == null || selected.exists(key)) && abstractDecl.isExtern != true && method.isStatic
						&& method.name != "new" && !BodyTyper.isGeneric(method))
						types.functionUnit(method);
					else {
						types.resultType(method);
						types.argumentTypes(method);
					}
				}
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

	function typeSingleClassBody(declaration:AstClass, typedClass:TypedClass, selected:Null<Map<String, Bool>>,
			classOutputs:Array<TypingOutput>):Null<Array<TypedFunction>> {
		if (selected != null && !hasSelectedMethod(declaration, selected)) {
			NullSafetyInitialization.check(session, declaration, typedClass.fields, null, false);
			return null;
		}
		var typedMethods = typeClassMethods(declaration, typedClass.fields, selected, false,
			session.representation.erasedNominalSubstitutions(declaration.name), null, classOutputs,
			typedClass.methods);
		if (declaration.isExtern != true
			&& externTyper.nativeLibrary(declaration.name, declaration.metadata) == null)
			for (method in declaration.methods) {
				var key = declaration.name + "." + method.name;
				if (BodyTyper.isGeneric(method) && !DynamicMethods.isDynamic(session, method, declaration.name)
					&& method.isExtern != true && (selected == null || selected.exists(key)))
					checkGenericBody(key, method, declaration.name, true, !method.isStatic, true);
			}
		return typedMethods;
	}

	function typeClassBodies(program:compiler.syntax.Ast.AstProgram, classes:Array<TypedClass>,
			selected:Null<Map<String, Bool>>, units:Array<TypingOutput>):Array<TypedClass> {
		var declarations = program.classes,
			byName = new SymbolMap<AstClass>(),
			methods:Array<Null<Array<TypedFunction>>> = [for (_ in classes) null],
			outputs:Array<Array<TypingOutput>> = [for (_ in classes) []],
			threads = compiler.ir.pipeline.IrFunctionStages.irThreads(),
			parallelEligible = threads > 1 && !reverseTypingOrder && !session.keepsCheckedBodies
				&& session.declarations.tolerated == null,
			workIndices:Null<Array<Int>> = null,
			workCount = classes.length;
		for (declaration in declarations)
			byName.set(SymbolTable.intern(declaration.name), declaration);
		if (selected != null && parallelEligible) {
			workIndices = [];
			for (index in 0...classes.length) {
				var classSym = SymbolTable.known(classes[index].name),
					declaration = classSym.isNone() ? null : byName.get(classSym);
				if (declaration != null && hasSelectedMethod(declaration, selected))
					workIndices.push(index);
			}
			workCount = workIndices.length;
		}
		var canParallel = parallelEligible && workCount >= 16;
		if (canParallel) {
			preForceInferredDeclarations(program, selected);
			var classDeclarations:Array<Null<AstClass>> = [for (typed in classes) {
				var sym = SymbolTable.known(typed.name);
				sym.isNone() ? null : byName.get(sym);
			}];
			ProgramTyperReuse.typeClassBodiesParallel(session, classes, classDeclarations, workIndices, threads,
				createClassBodyWorker, worker -> worker.session,
				(worker, declaration, typedClass, classOutputs) -> worker.typeSingleClassBody(declaration, typedClass,
				selected, classOutputs),
				methods, outputs);
		} else {
			for (index in typingOrder(classes.length)) {
				var classSym = SymbolTable.known(classes[index].name),
					declaration = classSym.isNone() ? null : byName.get(classSym);
				if (declaration != null)
					methods[index] = typeSingleClassBody(declaration, classes[index], selected, outputs[index]);
			}
		}
		for (classUnits in outputs)
			for (unit in classUnits)
				units.push(unit);
		return [for (index in 0...classes.length) {
			var typed = classes[index], typedMethods = methods[index];
			if (typedMethods == null) typed else {
				var nonNullMethods:Array<TypedFunction> = typedMethods;
				{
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
					methods: nonNullMethods,
					span: typed.span
				};
			}
		}];
	}

	static function hasSelectedMethod(declaration:AstClass, selected:Map<String, Bool>):Bool {
		var prefix = declaration.name + ".";
		if (selected.exists(prefix + "new"))
			return true;
		for (method in declaration.methods)
			if (selected.exists(prefix + method.name))
				return true;
		return false;
	}

	/**
	 * The methods of `classDecl`, their bodies typed unless `deferBodies` or `selected` leaves them out. With `declared`, the
	 * methods as the declaration pass typed them (`typeDeclaredClasses`), a method whose body is left out is that signature
	 * as it is, rather than one typed again in a unit of its own.
	 */
	function typeClassMethods(classDecl:AstClass, fields:Array<TypedField>, selected:Null<Map<String, Bool>>,
			deferBodies:Bool,
			substitutions:Map<String, CompilerType>,
			?specialization:compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation,
			?units:Array<TypingOutput>, ?declared:Array<TypedFunction>):Array<TypedFunction> {
		var typedMethods:Array<TypedFunction> = [],
			instanceInitializers:Array<TypedField> = [],
			hasConstructor = false,
			signatures:Null<SymbolMap<TypedFunction>> = null;
		var needsConstructorInitializers = !deferBodies
			&& (specialization != null || selected == null || selected.exists(classDecl.name + ".new"));
		if (needsConstructorInitializers)
			for (field in fields)
				if (!field.isStatic) {
					if (field.initializer != null)
						instanceInitializers.push(field);
					else if (compiler.types.TypedAst.TypedAstTools.hasStrippedInitializer(field)) {
						var astField:Null<compiler.syntax.Ast.AstField> = null;
						for (declaredField in classDecl.fields)
							if (!declaredField.isStatic && declaredField.name == field.name) {
								astField = declaredField;
								break;
							}
						if (astField != null && astField.initializer != null) {
							var initUnit = requiredTypes().hydrateStoredFieldInitializer(classDecl, astField,
								field.type);
							if (initUnit.initializer != null) {
								if (initUnit.output != null && units != null)
									units.push(initUnit.output);
								instanceInitializers.push({
									name: field.name,
									metadata: field.metadata,
									type: field.type,
									initializer: initUnit.initializer,
									inlineValue: field.inlineValue,
									isDynamicMethod: field.isDynamicMethod,
									readAccess: field.readAccess,
									writeAccess: field.writeAccess,
									isStatic: field.isStatic,
									isInline: field.isInline,
									isFinal: field.isFinal,
									span: field.span,
									nullSafetyOff: field.nullSafetyOff,
									warnings: initUnit.warnings
								});
							}
						}
					}
				}
		// With `units`, each method is a unit, typed into an output kept in declaration order.
		var methodsTyped:Array<Null<TypedFunction>> = [for (_ in classDecl.methods) null],
			methodUnits:Null<Array<Null<TypingOutput>>> = units == null ? null : [for (_ in classDecl.methods) null];
		// A generic owner's methods are typed outside any unit, as its requests are drained, so always in declaration order.
		var methodCount = classDecl.methods.length,
			reverseMethods = units != null && reverseTypingOrder;
		for (step in 0...methodCount) {
			var methodIndex = reverseMethods ? methodCount - 1 - step : step;
			var method = classDecl.methods[methodIndex];
			if (specialization != null && method.isStatic)
				continue;
			if (specialization == null && !method.isStatic && isConstrainedOwnerTemplate(classDecl.name))
				continue;
			// An `extern` method has no body: it is a native (`typeProgramPhases`).
			var genericDynamic = BodyTyper.isGeneric(method)
				&& DynamicMethods.isDynamic(session, method, classDecl.name);
			if ((BodyTyper.isGeneric(method) && !genericDynamic) || method.isExtern == true)
				continue;
			if (method.name == "new")
				hasConstructor = true;
			var qualified = classDecl.name + "." + method.name,
				typeBody = !deferBodies && (specialization != null || (selected == null || selected.exists(qualified)));
			if (!typeBody && declared != null) {
				if (signatures == null) {
					var sigMap = new SymbolMap<TypedFunction>();
					for (fn in declared)
						sigMap.set(SymbolTable.intern(fn.name), fn);
					signatures = sigMap;
				}
				var qualifiedSym = SymbolTable.known(qualified),
					signature = qualifiedSym.isNone() ? null : signatures.get(qualifiedSym);
				if (signature == null)
					throw new InternalError('The declaration pass typed no signature for method "$qualified"');
				methodsTyped[methodIndex] = signature;
				continue;
			}
			// An unannotated method of a declared class is typed in its own unit when its signature is first needed, and kept for
			// here. Its unit is merged in declaration order with the others, or at once without them.
			if (typeBody && specialization == null && hasOwnSlot(classDecl, method)
				&& requiredTypes().isInferred(method)) {
				var functionUnit = requiredTypes().functionUnit(method),
					typedMethod = functionUnit == null ? null : functionUnit.typed;
				if (functionUnit != null && typedMethod != null) {
					if (method.name == "new" && instanceInitializers.length > 0
						&& !compiler.semantic.ImplicitConstructors.isMemberwise(method))
						typedMethod = prependInstanceInitializers(typedMethod, classDecl.name, instanceInitializers);
					methodsTyped[methodIndex] = typedMethod;
					var output = functionUnit.output;
					if (output != null) {
						if (methodUnits != null)
							methodUnits[methodIndex] = output;
						else
							session.mergeUnits([output]);
					}
				}
				continue;
			}
			// A declared class's method body that fails is left out, with its output: its error is recorded and the next body is
			// typed. A specialization's fails the body that asked for it.
			var mark = session.checkpoint(), unit = units == null ? null : session.beginUnit();
			try {
				var physical = genericDynamic ? DynamicMethods.eraseParameters(method, substitutions) : substitutions,
					typedMethod = if (!typeBody)
						methodSignature(method, classDecl.name, physical,
						specialization == null ? null : specialization.name);
				// A generic class's body is typed with its own type parameters, then elaborated to the representation: the erased
				// class, an owner specialization, or a generic struct's one representation (docs/design/STRUCTS.md). A class's
				// specialization for a constrained parameter is typed for its arguments, which reach their members on the
				// argument (ADR 0032).
				else if (genericDynamic || (classDecl.typeParameters.length > 0
					&& (specialization == null
					|| specialization.policies.indexOf(compiler.semantic.GenericSpecializationPolicy.CONSTRAINED) < 0)))
					elaboratedMethod(classDecl.name, method, physical, specialization);
				else
					bodyTyper.typeFunction(method, classDecl.name, method.isStatic, physical,
						specialization == null ? null : specialization.name + "." + method.name, null,
						specialization == null ? null : specialization.name,
						specialization == null ? null : specialization.typeArguments);
				// A struct's memberwise constructor stores every field, so it does not run their initializers.
				if (method.name == "new" && typeBody && instanceInitializers.length > 0
					&& !compiler.semantic.ImplicitConstructors.isMemberwise(method))
					typedMethod = prependInstanceInitializers(typedMethod, classDecl.name, instanceInitializers,
						specialization == null ? null : session.representation.receiverType(classDecl.name,
						substitutions));
				methodsTyped[methodIndex] = typedMethod;
				if (unit != null)
					session.endUnit(unit);
				if (methodUnits != null)
					methodUnits[methodIndex] = unit;
			} catch (error:CompileError) {
				if (specialization != null || !typeBody)
					throw error;
				session.recover(mark, error);
			}
		}
		// The constructor as this compile typed its body; one it did not type again is only its signature (`methodSignature`).
		var constructor:Null<TypedFunction> = null;
		for (methodIndex in 0...methodsTyped.length) {
			var typedMethod = methodsTyped[methodIndex];
			if (typedMethod != null) {
				typedMethods.push(typedMethod);
				if (typedMethod.isConstructor && !deferBodies
					&& (specialization != null || (selected == null
					|| selected.exists(classDecl.name + "." + classDecl.methods[methodIndex].name))))
					constructor = typedMethod;
			}
		}
		if (units != null && methodUnits != null)
			for (unit in methodUnits)
				if (unit != null)
					units.push(unit);
		if (!hasConstructor
			&& classDecl.isStruct == true
			&& (specialization != null || !isConstrainedOwnerTemplate(classDecl.name))
			&& instanceInitializers.length > 0
			&& !deferBodies
			&& (specialization != null || (selected == null || selected.exists(classDecl.name + ".new")))) {
			if (specialization == null)
				session.recordComposedUnit(classDecl.name + ".new");
			var initBody = instanceInitializerBody(instanceInitializers, classDecl.name,
				specialization == null ? null : session.representation.receiverType(classDecl.name, substitutions)),
				ctorSpan = compiler.semantic.ImplicitConstructors.constructorSpan(classDecl);
			if (specialization == null) {
				typedMethods.push({
					name: classDecl.name + ".new",
					role: UserFunction,
					origin: null,
					typeArguments: null,
					owner: classDecl.name,
					physicalOwner: null,
					isStatic: false,
					isConstructor: true,
					arguments: [],
					result: TVoid,
					body: initBody,
					cells: [],
					cellCaptures: [],
					span: ctorSpan,
					warnings: []
				});
			} else {
				typedMethods.push({
					name: specialization.name + ".new",
					role: GenericFunction,
					origin: classDecl.name + ".new",
					originKind: compiler.types.TypedAst.FunctionOriginKind.Specialization,
					typeArguments: specialization.typeArguments,
					owner: classDecl.name,
					physicalOwner: specialization.name,
					isStatic: false,
					isConstructor: true,
					arguments: [],
					result: TVoid,
					body: initBody,
					cells: [],
					cellCaptures: [],
					span: ctorSpan,
					warnings: []
				});
			}
		}
		if (specialization == null && !deferBodies) {
			if (!hasConstructor && typedMethods.length > 0 && typedMethods[typedMethods.length - 1].isConstructor)
				constructor = typedMethods[typedMethods.length - 1];
			NullSafetyInitialization.check(session, classDecl, fields, constructor, constructor != null);
		}
		return typedMethods;
	}

	/**
	 * The method `method` of the generic `owner` for `substitutions`: the erased class's, or `specialization`'s. It is made from the
	 * method's body typed once (`GenericInstantiation.genericBody`) by the elaboration pass, which substitutes the owner's type
	 * parameters and any of the method's own that share an erased callback slot.
	 */
	function elaboratedMethod(owner:String, method:AstFunction, substitutions:Map<String, CompilerType>,
			specialization:Null<compiler.types.typing.TypeRepresentation.GenericOwnerRepresentation>):TypedFunction {
		var key = owner + "." + method.name,
			owners = BodyTyper.isGeneric(method) ? [owner, key] : [owner];
		return bodyTyper.elaborateFunction(bodyTyper.genericInstantiation.genericBody(method, owner, method.isStatic,
			false),
			specialization == null ? null : specialization.name + "." + method.name,
			specialization == null ? null : specialization.name,
			specialization == null ? null : specialization.typeArguments,
			new GenericElaboration(owners, substitutions, bodyTyper));
	}

	function isConstrainedOwnerTemplate(name:String):Bool {
		var declaration = session.classDecls.header(name);
		// A generic struct is never specialized: its one body is the template's (docs/design/STRUCTS.md).
		return declaration != null
			&& declaration.isStruct != true
			&& declaration.typeParameters.length > 0
			&& declaration.typeConstraints != null
			&& declaration.typeConstraints.length > 0;
	}

	function layoutNativeClasses(classes:Array<TypedClass>, ?keptClasses:Array<TypedClass>):Array<TypedClass> {
		var hasAny = false;
		for (classDecl in classes)
			if (classDecl.isNativeValue || classDecl.isFlat) {
				hasAny = true;
				break;
			}
		if (!hasAny)
			return classes;
		var byName = new SymbolMap<TypedClass>(),
			layoutsByTarget = new SymbolMap<SymbolMap<TypedNativeLayout>>(),
			targets = [
				"portable-abi32",
				"portable-abi64",
				"wasm32-wasi",
				"x86_64-pc-linux-gnu",
				"aarch64-unknown-linux-gnu"
			];
		if (targets.indexOf(session.nativeAbiTarget) < 0)
			targets.push(session.nativeAbiTarget);
		if (keptClasses != null)
			for (classDecl in keptClasses)
				byName.set(SymbolTable.intern(classDecl.name), classDecl);
		for (classDecl in classes)
			byName.set(SymbolTable.intern(classDecl.name), classDecl);
		for (target in targets) {
			var layouts = new SymbolMap<TypedNativeLayout>();
			if (keptClasses != null)
				for (classDecl in keptClasses)
					if (classDecl.isNativeValue || classDecl.isFlat)
						for (layout in classDecl.nativeLayouts)
							if (layout.target == target) {
								layouts.set(SymbolTable.intern(classDecl.name), layout);
								break;
							}
			for (classDecl in classes)
				if (classDecl.isNativeValue || classDecl.isFlat)
					computeNativeLayout(classDecl.name, target, byName, layouts, new SymbolMap());
			layoutsByTarget.set(SymbolTable.intern(target), layouts);
		}
		return [for (classDecl in classes) {
			var hasNativeLayout = classDecl.isNativeValue || classDecl.isFlat;
			if (!hasNativeLayout) classDecl else {
				var nativeLayouts:Array<TypedNativeLayout> = [
					for (target in targets)
						requiredNativeLayout(layoutsByTarget, target, classDecl.name)
				];
				session.registerNativeLayout(classDecl.name,
					requiredNativeLayout(layoutsByTarget, session.nativeAbiTarget, classDecl.name));
				{
					name: classDecl.name,
					genericParameters: classDecl.genericParameters,
					isValue: classDecl.isValue,
					isFlat: classDecl.isFlat,
					isPortable: classDecl.isPortable,
					isNativeValue: classDecl.isNativeValue,
					isNullSafe: classDecl.isNullSafe,
					nativeLayouts: nativeLayouts,
					base: classDecl.base,
					erasedStorage: classDecl.erasedStorage,
					interfaces: classDecl.interfaces,
					fields: classDecl.fields,
					methods: classDecl.methods,
					span: classDecl.span
				};
			}
		}];
	}

	/**
	 * Gives the session the native layouts of the flat and native-value classes before any body is typed, as `layoutNativeClasses`
	 * computes them again once the classes are typed: a body can read them, and an unannotated declaration's initializer or body is
	 * typed when its type is first needed, which can be while the classes are typed. A layout needs only the field types of those
	 * classes, so a value class's fields must be annotated: their types are its layout.
	 */
	function prepareNativeLayouts(declarations:Array<AstClass>, ?keptClasses:Array<TypedClass>):Void {
		var valueClasses:Array<{declaration:AstClass, isNativeValue:Bool}> = [];
		// The kept classes gave the session the last build's layouts, and a class of `declarations` may have none now.
		if (keptClasses != null)
			for (classDecl in declarations)
				session.forgetNativeLayout(classDecl.name);
		for (classDecl in declarations) {
			if (classDecl.isExtern == true || externTyper.nativeLibrary(classDecl.name, classDecl.metadata) != null)
				continue;
			var requestedValue = classDecl.isStruct == true || hasMetadata(classDecl.metadata, "value"),
				isNativeValue = validateRepresentationMetadata(classDecl.metadata, requestedValue);
			if (!requestedValue && !isNativeValue) {
				if (hasMetadata(classDecl.metadata, "assertLayout"))
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, "@:assertLayout requires a native layout",
						classDecl.span);
				continue;
			}
			for (field in classDecl.fields)
				if (!field.isStatic && field.type == null)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'${isNativeValue ? "Native value" : "Value"} field "${classDecl.name}.${field.name}" needs a type annotation: its type is part of the layout',
						field.span);
			// A generic value class is rejected when the class is typed: it has no layout.
			if (classDecl.typeParameters.length == 0)
				valueClasses.push({declaration: classDecl, isNativeValue: isNativeValue});
		}
		var records:Array<TypedClass> = [];
		for (entry in valueClasses) {
			var classDecl = entry.declaration,
				isFlat = StructProperties.evaluate(session.declarations,
					TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), [])).flat;
			if (!entry.isNativeValue && !isFlat)
				continue;
			records.push({
				name: classDecl.name,
				isValue: !entry.isNativeValue,
				isFlat: isFlat,
				isPortable: false,
				isNativeValue: entry.isNativeValue,
				nativeLayouts: [],
				base: null,
				interfaces: [],
				fields: [for (field in classDecl.fields) if (!field.isStatic) {
					name: field.name,
					metadata: field.metadata,
					type: session.declarations.types.fieldType(classDecl.name, field),
					initializer: null,
					inlineValue: null,
					readAccess: field.readAccess,
					writeAccess: field.writeAccess,
					isStatic: false,
					isInline: field.isInline,
					isFinal: field.isFinal,
					span: field.span,
					nullSafetyOff: NullSafety.turnsOff(field.metadata)
				}],
				methods: [],
				span: classDecl.span
			});
		}
		layoutNativeClasses(records, keptClasses);
		for (entry in valueClasses) {
			var declaration = entry.declaration;
			for (metadata in declaration.metadata)
				if (metadata.name == "assertLayout")
					validateLayoutAssertion(declaration.name, metadata);
		}
	}

	function validateLayoutAssertion(name:String, metadata:compiler.syntax.Ast.AstMetadata):Void {
		var layout = session.nativeLayoutsByName.get(name);
		if (layout == null)
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, "@:assertLayout requires a native layout", metadata.span);
		else {
			var args = metadata.arguments;
			if (args.length == 0 || args.length % 2 == 0)
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					"@:assertLayout expects a size followed by field names and offsets", metadata.span);

			function expected(index:Int):Int {
				return switch args[index] {
					case IntegerLiteral(value, _) if (value >= 0): value;
					case _:
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, "@:assertLayout expects a non-negative integer",
							metadata.span);
						0;
				}
			}

			var size = expected(0);
			if (layout.size != size)
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'sizeof<$name>() is ${layout.size}, expected $size',
					metadata.span);
			for (index in 0...Std.int(args.length / 2)) {
				var argument = 1 + index * 2;
				var field = switch args[argument] {
					case StringLiteral(value, _): value;
					case _:
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, "@:assertLayout expects a field name string",
							metadata.span);
						"";
				}
				var actual = Lambda.find(layout.fields, candidate -> candidate.name == field);
				if (actual == null)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Record "$name" has no field "$field"',
						metadata.span);
				else {
					var offset = expected(argument + 1);
					if (actual.offset != offset)
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
							'offsetof<$name>("$field") is ${actual.offset}, expected $offset',
							metadata.span);
				}
			}
		}
	}

	static function requiredNativeLayout(layoutsByTarget:SymbolMap<SymbolMap<TypedNativeLayout>>, target:String,
			name:String):TypedNativeLayout {
		var targetSym = SymbolTable.known(target),
			layouts = targetSym.isNone() ? null : layoutsByTarget.get(targetSym);
		if (layouts == null)
			throw new InternalError('Missing native layout target "$target"');
		var nameSym = SymbolTable.known(name),
			layout = nameSym.isNone() ? null : layouts.get(nameSym);
		if (layout == null)
			throw new InternalError('Missing native layout for "$name" on target "$target"');
		return layout;
	}

	function computeNativeLayout(name:String, target:String, classes:SymbolMap<TypedClass>,
			layouts:SymbolMap<TypedNativeLayout>,
			visiting:SymbolMap<Bool>):TypedNativeLayout {
		var nameSym = SymbolTable.intern(name),
			cached = layouts.get(nameSym);
		if (cached != null)
			return cached;
		var keySym = SymbolTable.intern(target + ":" + name), declaration = classes.get(nameSym);
		if (declaration == null || (!declaration.isNativeValue && !declaration.isFlat))
			throw new InternalError('Missing flat or native value record "$name"');
		if (visiting.exists(keySym))
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Flat value record "$name" contains a by-value layout cycle',
				declaration.span);
		visiting.set(keySym, true);
		var nested:Map<String, HxiTypeLayout> = [];
		for (field in declaration.fields)
			if (!field.isStatic)
				collectNestedNativeDeclarations(field.type, target, classes, layouts, visiting, nested, field.span);
		var layout:TypedNativeLayout = try NativeLayout.record(target, name, [for (field in declaration.fields)
			if (!field.isStatic) {
				name: field.name, type: compiler.types.StructProperties.isTagEnum(session.declarations,
					field.type) ? TInt : field.type, span: field.span
			}], nested, declaration.span) catch (error:haxe.Exception) {
				visiting.remove(keySym);
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Invalid flat value record "$name": ${Std.string(error)}',
					declaration.span);
				cast null;
			};
		visiting.remove(keySym);
		layouts.set(nameSym, layout);
		return layout;
	}

	function collectNestedNativeDeclarations(type:CompilerType, target:String, classes:SymbolMap<TypedClass>,
			layouts:SymbolMap<TypedNativeLayout>,
			visiting:SymbolMap<Bool>, result:Map<String, HxiTypeLayout>, span:SourceSpan):Void {
		switch type {
			case TAbstract(_, _, representation):
				collectNestedNativeDeclarations(representation, target, classes, layouts, visiting, result, span);
			case TInstance(NominalKind.NativeValue, name, arguments):
				if (arguments.length != 0)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'Generic native value field "$name" has no fixed layout', span);
				addNestedNativeDeclaration(name.name, target, classes, layouts, visiting, result);
			case TInstance(NominalKind.Class, name, arguments):
				if (arguments.length != 0)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Generic struct field "$name" has no fixed layout',
						span);
				addNestedNativeDeclaration(name.name, target, classes, layouts, visiting, result);
			case _:
		}
	}

	function addNestedNativeDeclaration(name:String, target:String, classes:SymbolMap<TypedClass>,
			layouts:SymbolMap<TypedNativeLayout>,
			visiting:SymbolMap<Bool>, result:Map<String, HxiTypeLayout>):Void {
		var nested = computeNativeLayout(name, target, classes, layouts, visiting);
		result.set(name, {size: nested.size, align: nested.alignment});
	}

	function erasureType(declaration:compiler.syntax.Ast.AstInterface, type:compiler.syntax.Ast.AstType,
			span:SourceSpan):CompilerType {
		return session.representation.physicalType(type, span,
			session.representation.erasedNominalSubstitutions(declaration.name));
	}

	static function hasMetadata(metadata:Array<compiler.syntax.Ast.AstMetadata>, name:String):Bool {
		for (entry in metadata)
			if (entry.name == name)
				return true;
		return false;
	}

	static function validateStructPropertyMetadata(classDecl:AstClass, isValue:Bool, isNativeValue:Bool):Void {
		for (metadata in classDecl.metadata)
			if (metadata.name == "flat" || metadata.name == "portable") {
				if (metadata.arguments.length != 0)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:${metadata.name} does not accept arguments',
						metadata.span);
				if (!isValue && !isNativeValue)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'@:${metadata.name} may only assert a value struct layout', metadata.span);
			}
	}

	function validateRepresentationMetadata(metadata:Array<compiler.syntax.Ast.AstMetadata>, isValue:Bool):Bool {
		var hasRepresentation = false;
		for (entry in metadata)
			if (entry.name == "repr") {
				if (hasRepresentation)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, 'Duplicate @:repr metadata', entry.span);
				hasRepresentation = true;
				if (entry.arguments.length != 1)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:repr requires exactly one string argument',
						entry.span);
				var representation:Null<String> = null;
				switch entry.arguments[0] {
					case StringLiteral(value, _):
						representation = value;
					case _:
						BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:repr requires exactly one string argument',
							entry.span);
				}
				if (representation == null)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:repr requires exactly one string argument',
						entry.span);
				if (representation != "C")
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
						'Unsupported native representation "$representation"', entry.span);
				if (!isValue)
					BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH, '@:repr("C") requires @:value', entry.span);
			}
		return hasRepresentation;
	}

	/** The signature of `method` of `owner`, named after `physicalOwner` when it is a specialization's. */
	function methodSignature(method:AstFunction, owner:String, ?substitutions:Map<String, CompilerType>,
			?physicalOwner:String):TypedFunction {
		var named = physicalOwner ?? owner;
		var argumentTypes = bodyTyper.argumentTypesOf(method, substitutions),
			arguments:Array<compiler.types.TypedAst.TypedArgument> = [for (index in 0...method.arguments.length)
				{
					local: new TypedLocal(method.arguments[index].name), type: argumentTypes[index]
				}],
			result = substitutions == null ? bodyTyper.functionResultType(method,
				method.span) : session.declarations.types.resultType(method, substitutions);
		for (argument in arguments)
			if (NativeLayout.containsNativeMemoryOnlyType(argument.type))
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'C types and native records cannot be passed by value in function "${owner}.${method.name}"',
					method.span);
		if (NativeLayout.containsNativeMemoryOnlyType(result))
			BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
				'C types and native records cannot be returned by value from function "${owner}.${method.name}"',
				method.span);
		return {
			name: named + "." + method.name,
			role: UserFunction,
			owner: owner,
			isStatic: method.isStatic,
			isConstructor: method.name == "new",
			arguments: arguments,
			result: result,
			dispatchEntry: (method.name == "new" || !DefaultArguments.hasDispatchEntry(method.arguments,
				argumentTypes, session.relations))
				? null : DefaultArguments.dispatchName(named
				+ "." + method.name),
			cells: EMPTY_CELLS,
			cellCaptures: EMPTY_CAPTURES,
			span: method.span
		};
	}

	function instanceInitializerBody(fields:Array<TypedField>, className:String,
			?receiverType:CompilerType):Null<TypedBody> {
		if (fields.length == 0)
			return null;
		var b = bodyTyper.bodyBuilder;
		b.begin();
		var rootMark = b.markStmts(),
			receiver = receiverType == null ? TInstance(NominalKind.Class, DeclarationId.of(className),
				[]) : receiverType;
		for (field in fields) {
			var initializer = field.initializer;
			if (initializer == null) {
				b.abort();
				throw new InternalError('Missing initializer for "$className.${field.name}"');
			}
			var receiverId = b.emitLocal(TypedLocal.RECEIVER, receiver, field.span),
				valueId = TypedTypeMap.copyRawExpr(initializer, TypedBody.initializerExpr(initializer), b);
			b.pushStmt(b.emitFieldAssignId(receiverId, field.name, valueId, field.span));
		}
		return b.finishDirect(b.commitStmts(rootMark), fields.length);
	}

	function prependInstanceInitializers(method:TypedFunction, className:String, fields:Array<TypedField>,
			?receiverType:CompilerType):TypedFunction {
		if (fields.length == 0)
			return method;
		var b = bodyTyper.bodyBuilder;
		b.begin();
		var rootMark = b.markStmts(),
			receiver = receiverType == null ? TInstance(NominalKind.Class, DeclarationId.of(className),
				[]) : receiverType;
		for (field in fields) {
			var initializer = field.initializer;
			if (initializer == null) {
				b.abort();
				throw new InternalError('Missing initializer for "$className.${field.name}"');
			}
			var receiverId = b.emitLocal(TypedLocal.RECEIVER, receiver, field.span),
				valueId = TypedTypeMap.copyRawExpr(initializer, TypedBody.initializerExpr(initializer), b);
			b.pushStmt(b.emitFieldAssignId(receiverId, field.name, valueId, field.span));
		}
		var existingBody = method.body;
		if (existingBody != null)
			for (i in 0...existingBody.rootCount)
				b.pushStmt(TypedTypeMap.copyRawStmt(existingBody, existingBody.poolAt(existingBody.rootStart + i), b));
		var count = b.stmtStack.length - rootMark,
			compactBody = b.finishDirect(b.commitStmts(rootMark), count);
		if (existingBody != null)
			existingBody.release();
		return {
			name: method.name,
			role: method.role,
			origin: method.origin,
			originKind: method.originKind,
			typeArguments: method.typeArguments,
			owner: method.owner,
			physicalOwner: method.physicalOwner,
			isStatic: method.isStatic,
			isConstructor: method.isConstructor,
			isInline: method.isInline,
			isKept: method.isKept,
			isExposed: method.isExposed,
			isNullSafe: method.isNullSafe,
			arguments: method.arguments,
			result: method.result,
			dispatchEntry: method.dispatchEntry,
			body: compactBody,
			cells: method.cells,
			cellCaptures: method.cellCaptures,
			span: method.span,
			warnings: method.warnings
		};
	}

	function validateInterfaceImplementation(classDecl:AstClass, interfaceInstance:CompilerType,
			classSubstitutions:Map<String, CompilerType>,
			span:SourceSpan):Void {
		var interfaceName = switch interfaceInstance {
			case TInstance(Interface, name, _): name;
			default:
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER, "Implemented type must be an interface", span);
				return;
		};
		// Every enum value is an `EnumValue` without declaring it, and nothing else is: an object that declared it would pass a
		// test for one.
		if (interfaceName == DeclarationId.ENUM_VALUE)
			BodyTyper.fail(DiagnosticCode.CONFORMANCE,
				'Class "${classDecl.name}" cannot implement EnumValue: only an enum value is one', span);
		if (StructProperties.isConstraintType(interfaceInstance)) {
			var property = interfaceName == DeclarationId.FLAT ? "Flat" : "Portable",
				actual = TInstance(NominalKind.Class, DeclarationId.of(classDecl.name), []);
			if (!session.relations.satisfiesConstraint(actual, interfaceInstance)) {
				var detail = session.relations.constraintFailure(actual, interfaceInstance);
				BodyTyper.fail(DiagnosticCode.NATIVE_OR_CATCH,
					'Struct "${classDecl.name}" does not satisfy $property: $detail', span);
			}
			return;
		}
		if (!session.interfaceDecls.existsById(interfaceName.symbol))
			return;
		var interfaceDecl = session.interfaceDecls.getById(interfaceName.symbol),
			interfaceSubstitutions = session.representation.nominalSubstitutions(interfaceInstance);
		for (baseType in interfaceDecl.bases) {
			var baseInstance = session.declarations.resolve(baseType, interfaceDecl.span, interfaceSubstitutions),
				base = BodyTyper.inheritanceName(baseType);
			if (!session.interfaceDecls.exists(base) && !StructProperties.isConstraintType(baseInstance))
				throw new CompileError(Diagnostic.unresolved(DiagnosticCode.DECLARATION_OR_MODIFIER,
					UnresolvedNameKind.WantedInterface, base, span));
			validateInterfaceImplementation(classDecl, baseInstance, classSubstitutions, span);
		}
		InterfaceProperties.validateImplementation(session, bodyTyper, classDecl, interfaceDecl,
			interfaceSubstitutions);
		for (method in interfaceDecl.methods) {
			// The accessors its variables and properties imply: the class's hidden ones are made to match
			// (`InterfaceFieldAccessors`), and a `get` or `set` side's, which the variable's check found, is checked in Haxe's words.
			var implied = AstFunctions.hasMetadata(method, InterfaceFieldAccessors.GENERATED);
			if (implied && InterfaceFieldAccessors.isHiddenAccessor(method.name))
				continue;
			var implementation = bodyTyper.findMethod(classDecl.name, method.name);
			if (method.isDynamic == true && (implementation == null || implementation.isStatic)) {
				var variable = MemberAccess.classField(session, classDecl.name, method.name, false);
				if (variable != null)
					BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'Field ${method.name} has different property access than in $interfaceName (${InterfaceProperties.kindOf(variable.field)} should be dynamic method)',
						InterfaceProperties.nameSpan(variable.field.span, method.name));
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'Field ${method.name} needed by $interfaceName is missing',
					InterfaceProperties.classNameSpan(classDecl));
			}
			if (implementation == null || implementation.isStatic)
				BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
					'${classDecl.isStruct == true ? "Struct" : "Class"} "${classDecl.name}" does not implement "$interfaceName.${method.name}"',
					span);
			else {
				var implementationName = implementation.owner + "." + method.name,
					implementationMethod = session.signatures.get(implementationName);
				// An intrinsic instance method (`Span.get`) has no body for an interface's slot to call.
				if (implementationMethod != null
					&& IntrinsicMembers.isMember(implementationName, implementationMethod))
					BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
						'"$implementationName" cannot implement "$interfaceName.${method.name}": the compiler expands each call of it, so it has no body to call',
						span);
				if (implementationMethod != null) {
					var isDynamic = DynamicMethods.isDynamic(session, implementationMethod, implementation.owner),
						expectsDynamic = method.isDynamic == true;
					if (expectsDynamic && !MemberAccess.isPublicMethod(session, implementation.owner, method.name))
						BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
							'Field ${method.name} should be public as requested by $interfaceName',
							InterfaceProperties.methodNameSpan(implementationMethod));
					if (isDynamic != expectsDynamic) {
						var actualKind = isDynamic ? "dynamic method" : "method",
							expectedKind = expectsDynamic ? "dynamic method" : "method";
						BodyTyper.fail(DiagnosticCode.DECLARATION_OR_MODIFIER,
							'Field ${method.name} has different property access than in $interfaceName ($actualKind should be $expectedKind)',
							InterfaceProperties.methodNameSpan(implementationMethod));
					}
				}
				// An inherited implementation's signature is in its own class's parameters, bound by how this class extends it.
				var implementationSubstitutions = classSubstitutions;
				if (implementation.owner != classDecl.name) {
					var instance = TInstance(Class, DeclarationId.of(classDecl.name),
						[for (parameter in classDecl.typeParameters) {
							var substituted = classSubstitutions.get(parameter);
							if (substituted == null)
								throw new InternalError('Missing class type parameter "$parameter"');
							substituted;
						}]),
							projected = session.declarations.inheritance.project(instance, implementation.owner);
					if (projected != null)
						implementationSubstitutions = session.representation.nominalSubstitutions(projected);
				}
				if (implementationMethod == null
					|| !meetsSignature(implementationMethod, method, implementationSubstitutions,
					interfaceSubstitutions)) {
					if ((implied || method.isDynamic == true) && implementationMethod != null)
						BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
							'Field ${method.name} has different type than in $interfaceName',
							InterfaceProperties.methodNameSpan(implementationMethod));
					BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
						'Method "${classDecl.name}.${method.name}" does not match interface "$interfaceName"',
						span);
				}
				if (implementationMethod != null)
					failKeptBeyond(classDecl.name, implementationMethod, interfaceName.name, method);
			}
		}
	}

	/**
	 * Fails when `implementation` keeps an argument (`@:escaping`) that `interfaceName`'s `method` does not let it keep, or
	 * does not borrow one that `method` borrows only for the call (`@:scoped`).
	 */
	static function failKeptBeyond(owner:String, implementation:AstFunction, interfaceName:String,
			method:AstFunction):Void {
		var kept = DeclarationIndex.keptBeyond(implementation, method);
		if (kept != null)
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Method "$owner.${method.name}" may keep its argument "$kept" (@:escaping), which interface "$interfaceName" does not let it keep',
				implementation.span);
		var unscoped = DeclarationIndex.unscopedBeyond(implementation, method);
		if (unscoped != null)
			BodyTyper.fail(DiagnosticCode.TYPE_CONSTRAINT,
				'Method "$owner.${method.name}" may keep its argument "$unscoped", which interface "$interfaceName" borrows only for the call (@:scoped)',
				implementation.span);
	}

	/**
	 * Whether `left`, a method that implements `right`, meets its signature: the same types and optional flags, except that a
	 * function type may differ in its escape marks as far as `TypeRelations.standsInSignature` lets it.
	 */
	function meetsSignature(left:AstFunction, right:AstFunction, ?leftSubstitutions:Map<String, CompilerType>,
			?rightSubstitutions:Map<String, CompilerType>):Bool {
		if (right.isDynamic == true) {
			var leftParameters = BodyTyper.functionTypeParameters(left),
				rightParameters = BodyTyper.functionTypeParameters(right);
			if (leftParameters.length != rightParameters.length)
				return false;
			if (leftParameters.length > 0) {
				var nextLeft:Map<String, CompilerType> = leftSubstitutions == null
					? [] : [for (name => type in leftSubstitutions) name => type];
				var nextRight:Map<String, CompilerType> = rightSubstitutions == null
					? [] : [for (name => type in rightSubstitutions) name => type];
				for (index in 0...leftParameters.length) {
					var parameter = TTypeParameter(DeclarationId.of(right.name), rightParameters[index]);
					nextLeft.set(leftParameters[index], parameter);
					nextRight.set(rightParameters[index], parameter);
				}
				leftSubstitutions = nextLeft;
				rightSubstitutions = nextRight;
			}
		}
		if (left.arguments.length != right.arguments.length
			|| !TypeRelations.standsInSignature(session.declarations.types.resultType(left, leftSubstitutions),
			session.declarations.types.resultType(right, rightSubstitutions)))
			return false;
		// Haxe compares the optional flags too (`Not_matching_optional`), and `?x:Int` is `Null<Int>`.
		var leftArguments = session.declarations.types.argumentTypes(left, leftSubstitutions),
			rightArguments = session.declarations.types.argumentTypes(right, rightSubstitutions);
		for (i in 0...left.arguments.length)
			if (AstPredicates.isOptionalArgument(left.arguments[i])
				!= AstPredicates.isOptionalArgument(right.arguments[i])
				|| !TypeRelations.standsInSignature(DeclarationIndex.comparedArgumentType(rightArguments[i],
				session.relations), DeclarationIndex.comparedArgumentType(leftArguments[i], session.relations)))
				return false;
		return true;
	}

	/**
	 * Whether `method` is an intrinsic the standard library declares (`BuiltinMethodCalls.expandsEachCall`): an `extern` without a
	 * body or a native binding. The compiler expands a call by the function's qualified name, so no other declaration can be
	 * one. A built-in type's method declared `extern` must be one the compiler implements: it has no other implementation.
	 */
	static function isIntrinsic(classDecl:AstClass, method:AstFunction):Bool {
		var name = classDecl.name + "." + method.name;
		if (AstFunctions.hasMetadata(method, "hlNative") || AstFunctions.hasMetadata(method, "cNative"))
			return false;
		if (!BuiltinMethodCalls.expandsEachCall(name)) {
			if (BuiltinMethods.declares(classDecl.name))
				BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					'Built-in method "$name" is declared extern, but the compiler does not implement it', method.span);
			return false;
		}
		if (!method.body.isEmpty())
			BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
				'Intrinsic "$name" cannot have a body: the compiler expands each call', method.span);
		return true;
	}

	/**
	 * `@:overload(function(arguments) {})` gives a built-in method another parameter list, which a call takes when its argument
	 * count fits (`BuiltinMethodCalls.declaredBuiltinCallId`): it shares the method's type parameters and result, so its arguments are
	 * written with their types and its body is empty. Only a built-in method the compiler implements has one, as only its
	 * calls choose between forms (ADR 0030).
	 */
	static function checkOverloads(method:AstFunction, owner:Null<AstClass>):Void {
		var metadata = method.metadata;
		if (metadata == null)
			return;
		for (entry in metadata)
			if (entry.name == "overload") {
				if (owner == null
					|| method.isExtern != true
					|| !BuiltinMethodCalls.implementsBuiltinMethod(owner.name + "." + method.name))
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:overload is only for a built-in method the compiler implements', entry.span);
				var form = entry.arguments.length == 1 ? switch entry.arguments[0] {
					case Lambda(arguments, statements, _, _, _, _, generic):
						statements.length == 0 && generic == null
							&& [for (argument in arguments) if (AstFunctions.isInferred(argument.type)) argument].length
							== 0;
					default: false;
				} : false;
				if (!form)
					BodyTyper.fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'@:overload takes one function(arguments) {} whose arguments are written with their types',
						entry.span);
			}
	}

	/**
	 * Each intrinsic `classDecl` declares is an `extern` without a body: the compiler expands its calls, so a body would
	 * never run. (That the standard library declares every intrinsic, `StdlibNamesMain` checks.)
	 */
	static function requireIntrinsics(classDecl:AstClass):Void {
		var members = StdlibNames.intrinsicsOf(classDecl.name);
		if (members.length > 0)
			for (method in classDecl.methods)
				if (method.isExtern != true && members.indexOf(method.name) >= 0)
					BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						'Intrinsic "${classDecl.name}.${method.name}" must be declared extern, without a body: the compiler expands each call',
						method.span);
	}

	static function rejectNativeBinding(fn:compiler.syntax.Ast.AstFunction, name:String):Void {
		if (fn.metadata != null)
			for (entry in fn.metadata)
				if (entry.name == "cNative")
					BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						'@:${entry.name} binds only an extern function; "$name" has a body, which would run instead',
						entry.span);
				else if (entry.name == "nonBlocking")
					BodyTyper.fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
						'@:nonBlocking describes only a @:cNative extern function; "$name" has a body', entry.span);
	}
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
		var dot = name.lastIndexOf("."), owner = dot > 0 ? classOf(name.substr(0, dot)) : null;
		if (owner == null)
			return true;
		if (owner.isExtern == true)
			return false;
		var method = name.substr(dot + 1);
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

	/** Direct column walk when `fn.body` is present. */
	public static function reachesOfFunction(fn:TypedFunction, note:(String) -> Void, create:(String) -> Void):Void {
		var body = fn.body;
		if (body != null)
			body.reaches(note, create);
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
		while (walked < functions.length) {
			var fn = functions[walked++];
			if (!unchanged(fn))
				reachesOfFunction(fn, note, create);
			else
				followKept(fn.name);
		}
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
		return result;
	}
}
