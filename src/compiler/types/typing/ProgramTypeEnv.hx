package compiler.types.typing;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.Symbol.SymbolMap;
import compiler.runtime.CompilerIntrinsics;
import compiler.runtime.RuntimeType;
import compiler.semantic.DeclarationFacts.FactAspect;
import compiler.semantic.DeclarationPrints;
import compiler.semantic.DeclarationReads;
import compiler.semantic.DeclarationTable;
import compiler.semantic.SemanticProgram;
import compiler.semantic.SemanticProgram.SemanticMethodInfo;
import compiler.semantic.StaticExtensionTable;
import compiler.semantic.UnitScopeTable;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstEnum;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstInterface;
import compiler.types.DeclarationIndex;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedNativeLayout;
import compiler.types.analysis.PurityAnnotations;
import compiler.types.analysis.PurityInference;
import compiler.types.analysis.PurityInference.PurityTables;
import compiler.types.analysis.PurityInference.PurityNames;
import compiler.types.analysis.ReceiverMutationInference;
import compiler.types.typing.generators.FlagsGenerator;
import compiler.types.typing.enums.RawEnumGenerator;

/**
 * Immutable program-wide type environment shared across the main `TypingSession` and all parallel worker sessions.
 *
 * Populated during program setup (`bindSemantic`, `bindNominalDeclarations`, purity/no-return analysis, native layout and
 * extern registration, and `prewarmForParallel`), then strictly read-only during body typing. Per-worker read recording
 * (`DeclarationReads`) stays on each `TypingSession`'s lightweight `declarations`, `relations`, and `signatures` overlays.
 */
class ProgramTypeEnv {
	/** Registered native external function signatures. */
	public final externals:Map<String, {arguments:Array<CompilerType>, result:CompilerType}>;

	/** Target ABI name used for native value layouts. */
	public final nativeAbiTarget:String;

	/** Native/flat value layouts keyed by class name for `nativeAbiTarget`. */
	public final nativeLayoutsByName:Map<String, TypedNativeLayout>;

	/** Native/flat value layouts keyed by `SymbolId` for `nativeAbiTarget`. */
	public final nativeLayoutsById:SymbolMap<TypedNativeLayout>;

	/** Functions known never to return (`@:noReturn` or inferred). */
	public var noReturnFunctions:Map<String, Bool>;

	/** Validated bitmasks for `@:flags` enum abstracts. */
	public final flagsMasks:Map<String, Int64>;

	/** Functions bound as direct C native calls. */
	public final cNativeFunctions:Map<String, Bool>;

	/** Canonical program declarations bound by `bindSemantic`. */
	public var declarations(default, null):DeclarationIndex;

	/** The syntax of the build being typed (`SemanticProgram.written`), bound by `bindSemantic`. */
	public var written(default, null):compiler.syntax.Ast.AstProgram = {
		packageName: null,
		imports: [],
		aliases: [],
		enums: [],
		abstracts: [],
		interfaces: [],
		classes: [],
		functions: []
	};

	/** Canonical type relation queries bound by `bindSemantic`. */
	public var relations(default, null):TypeRelations;

	/** Canonical function signatures table bound by `bindSemantic`. */
	public var signatures(default,
		null):DeclarationTable<AstFunction> = new DeclarationTable<AstFunction>(FactAspect.Signature,
		FactAspect.Signature, DeclarationPrints.KIND_FUNCTIONS);

	/**
	 * What the program knows of each method, by name. Its values are flat records, so they stay in a map: a lookup goes through
	 * `methodInfoOf`, which reads the method's signature.
	 */
	public var methodInfo(default, null):Map<String, SemanticMethodInfo> = [];

	/**
	 * `signatures` and `methodInfo` by owner, then member name, as the program bound last has them; a lookup of a member reads its
	 * signature (`readSignature`).
	 */
	public var signaturesByOwner(default, null):Map<String, Map<String, AstFunction>> = [];

	public var signaturesByOwnerId(default, null):SymbolMap<Map<String, AstFunction>> = new SymbolMap();

	public var methodsByOwner(default, null):Map<String, Map<String, SemanticMethodInfo>> = [];

	public var methodsByOwnerId(default, null):SymbolMap<Map<String, SemanticMethodInfo>> = new SymbolMap();

	/** The program's static extensions (`StaticExtensions`), from the program bound last. */
	public var staticExtensions(default, null):StaticExtensionTable = StaticExtensionTable.empty();

	/** Per-file in-scope unit-bearing `abstract(Float)` types (`UnitScopeTable`). */
	public var unitScopes(default, null):UnitScopeTable = UnitScopeTable.empty();

	/** Canonical nominal declaration tables bound by `bindSemantic` / `bindNominalDeclarations`. */
	public var classDecls(default, null):DeclarationTable<AstClass>;

	public var interfaceDecls(default, null):DeclarationTable<AstInterface>;

	public var enumDecls(default, null):DeclarationTable<AstEnum>;

	public var enumAbstractDecls(default, null):DeclarationTable<AstAbstract>;

	public var abstractDecls(get, never):DeclarationTable<AstAbstract>;

	inline function get_abstractDecls():DeclarationTable<AstAbstract>
		return declarations.abstracts;

	/** Static and module functions inferred pure by `PurityInference`. */
	public var inferredPureFunctions:Map<String, Bool> = [];

	/** Shared precomputed purity tables (overridden methods, accessors, constructors) reused by workers. */
	public var sharedPurityTables(default, null):Null<PurityTables> = null;

	/** Gives the inference the program's purity was found with, whose tables `createLocalPurity` takes (`ProgramFacts.inference`). */
	var programInference:Null<() -> Null<PurityTables>> = null;

	/** `--check-reuse`: the tables taken from `programInference` are compared with tables made from this session's declarations. */
	var checkPurityTables = false;

	/** Whether to record `UnitRecords.lambdaTrailingValues`: `CompileOptions.lambdaTrailingValues`. */
	public var recordsLambdaTrailingValues = false;

	/** The helpers the last build made that this one may keep (`keptHelper`). */
	public var keptHelpers:Null<Map<String, TypedFunction>> = null;

	var enumsByFile:Null<Map<String, Array<{name:String, declaration:AstEnum}>>> = null;

	var enumAbstractsByFile:Null<Map<String, Array<AstAbstract>>> = null;

	var boundSemantic:Null<SemanticProgram> = null;

	var helperSpans:Map<String, SourceSpan> = [];

	/** Whether `helperSpans` holds the bound program's declarations (`indexHelperSpans`). */
	var helperSpansIndexed = false;

	final builtinHelperSpan:SourceSpan = SourceSpan.generated("value-equality");

	@:processWide("a shared empty value, never added to")
	static final noEnums:Array<{name:String, declaration:AstEnum}> = [];

	@:processWide("shared empty placeholder declarations before bindSemantic")
	static final emptyDeclarations:DeclarationIndex = DeclarationIndex.registered({
		packageName: null,
		imports: [],
		aliases: [],
		enums: [],
		abstracts: [],
		interfaces: [],
		classes: [],
		functions: []
	}, null, false, SourceSpan.generated("empty"));

	@:processWide("shared empty placeholder relations before bindSemantic")
	static final emptyRelations:TypeRelations = new TypeRelations(emptyDeclarations);

	public function new(externals:Null<Map<String, {arguments:Array<CompilerType>, result:CompilerType}>>,
			?nativeAbiTarget:String) {
		this.externals = externals == null ? [] : externals;
		this.nativeAbiTarget = nativeAbiTarget == null ? "portable-abi64" : nativeAbiTarget;
		this.nativeLayoutsByName = [];
		this.nativeLayoutsById = new SymbolMap();
		this.noReturnFunctions = [];
		this.flagsMasks = [];
		this.cNativeFunctions = [];
		this.declarations = emptyDeclarations;
		this.relations = emptyRelations;
		this.classDecls = emptyDeclarations.classes;
		this.interfaceDecls = emptyDeclarations.interfaces;
		this.enumDecls = emptyDeclarations.enums;
		this.enumAbstractDecls = emptyDeclarations.enumAbstracts;
	}

	/** Binds program-wide semantic tables from `semantic`. */
	public function bindSemantic(semantic:SemanticProgram):Void {
		flagsMasks.clear();
		helperSpans.clear();
		helperSpansIndexed = false;
		boundSemantic = semantic;

		written = semantic.written;
		declarations = semantic.declarations;
		relations = semantic.relations;
		signatures = new DeclarationTable(FactAspect.Signature, FactAspect.Signature, DeclarationPrints.KIND_FUNCTIONS,
			semantic.signatures);
		declarations.bindTableMaterializer(signatures);
		methodInfo = semantic.methodInfo;
		signaturesByOwner = semantic.signaturesByOwner;
		signaturesByOwnerId = semantic.signaturesByOwnerId;
		methodsByOwner = semantic.methodsByOwner;
		methodsByOwnerId = semantic.methodsByOwnerId;
		signatures.reads = declarations.reads;
		staticExtensions = semantic.staticExtensions;
		unitScopes = semantic.unitScopes;
		enumDecls = declarations.enums;
		enumsByFile = semantic.enumsByFile;
		enumAbstractsByFile = semantic.enumAbstractsByFile;
		enumAbstractDecls = declarations.enumAbstracts;
		sharedPurityTables = semantic.fastPurityTables;
	}

	/** Binds class and interface declaration tables after `bindSemantic`. */
	public function bindNominalDeclarations():Void {
		interfaceDecls = declarations.interfaces;
		classDecls = declarations.classes;
	}

	/** Pre-warms every lazy read-only cache so parallel workers can share this environment safely. */
	public function prewarmForParallel():Void {
		declarations.prewarmForParallel();
		declarations.bindTableMaterializer(signatures);
		enumsInFile("", enumDecls, false, null);
		enumAbstractsInFile("", enumAbstractDecls, false, null);
		if (declarations.reads != null)
			declarations.reads.facts.existing(FactAspect.Signature, "");
	}

	/** What the program knows of method `name`, or null: a read of its signature. */
	public function methodInfoOf(name:String, sessionSignatures:DeclarationTable<AstFunction>,
			recorder:Null<DeclarationReads>):Null<SemanticMethodInfo> {
		if (recorder != null)
			recorder.read(FactAspect.Signature, name);
		var found = methodInfo.get(name);
		if (found == null) {
			var miss = sessionSignatures.onMiss;
			if (miss != null) {
				miss(name);
				found = methodInfo.get(name);
			}
		}
		return found;
	}

	/**
	 * Places each declaration of the bound program, on the first helper asked for: most fast-path typings ask for none. The program
	 * says where a declaration is, which the declaration tables need not: they keep the object of one an edit only moved. Tables
	 * answer for what the program does not declare yet (`DeclarationIndex.isLazy`).
	 */
	function indexHelperSpans():Void {
		var semantic = boundSemantic;
		if (helperSpansIndexed || semantic == null)
			return;
		helperSpansIndexed = true;
		for (declaration in semantic.program.enums)
			helperSpans.set(declaration.name, declaration.span);
		for (declaration in semantic.program.classes)
			helperSpans.set(declaration.name, declaration.span);
		for (declaration in semantic.program.abstracts)
			helperSpans.set(declaration.name, declaration.span);
	}

	/**
	 * A shared generated implementation belongs to the type, independently of which caller requested it. A helper placed at a
	 * declaration holds positions in that declaration: the unit being typed reads its place and text (`FactAspect.Location`), so a
	 * helper kept from the last build is made again once the declaration moves or changes, not when the rest of its file does.
	 */
	public function helperSpan(type:CompilerType, fallback:SourceSpan, sessionDeclarations:Null<DeclarationIndex>,
			sessionClassDecls:DeclarationTable<AstClass>, sessionEnumDecls:DeclarationTable<AstEnum>,
			recorder:Null<DeclarationReads>):SourceSpan {
		return switch type {
			case TNullable(element): helperSpan(element, fallback, sessionDeclarations, sessionClassDecls,
				sessionEnumDecls, recorder);
			case TInstance(_, name, _), TAbstract(name, _, _):
				indexHelperSpans();
				var span = helperSpans.get(name.name);
				if (span == null && sessionDeclarations != null) {
					var cls = sessionClassDecls.entryById(name.symbol);
					if (cls != null)
						span = cls.span;
					else {
						var en = sessionEnumDecls.entryById(name.symbol);
						if (en != null)
							span = en.span;
						else {
							var abs = sessionDeclarations.abstracts.entryById(name.symbol);
							if (abs != null)
								span = abs.span;
						}
					}
					if (span != null)
						helperSpans.set(name.name, span);
				}
				if (span == null)
					builtinHelperSpan;
				else {
					if (recorder != null && span.generatedReason == null)
						recorder.read(FactAspect.Location, name.name);
					span;
				}
			// A structural type (an array, a map, an anonymous structure, a function) belongs to no declaration: its helper carries the
			// generated span, never the span of whichever caller asked first.
			case _: builtinHelperSpan;
		};
	}

	/**
	 * The enums declared in the file at `path`. A bare case name resolves against its own file's enums, so this replaces
	 * a scan of every enum in the program for each identifier typed. `declarations.enums` is final, so the index lasts
	 * until the next `bindSemantic`.
	 */
	public function enumsInFile(path:String, sessionEnumDecls:DeclarationTable<AstEnum>, isLazy:Bool,
			recorder:Null<DeclarationReads>):Array<{
				name:String,
				declaration:AstEnum
			}> {
		if (isLazy) {
			var found:Null<Array<{name:String, declaration:AstEnum}>> = null;
			for (name => declaration in sessionEnumDecls.loadedEntries())
				if (declaration.span.file.path == path) {
					if (found == null)
						found = [];
					found.push({name: name, declaration: declaration});
				}
			if (recorder != null && found != null)
				for (entry in found)
					recorder.read(FactAspect.Members, entry.name);
			return found == null ? noEnums : found;
		}
		var index = enumsByFile;
		if (index == null) {
			index = [];
			for (name => declaration in sessionEnumDecls.withoutReads()) {
				var filePath = declaration.span.file.path,
					entries = index.get(filePath);
				if (entries == null) {
					entries = [];
					index.set(filePath, entries);
				}
				entries.push({name: name, declaration: declaration});
			}
			enumsByFile = index;
			var sem = boundSemantic;
			if (sem != null)
				sem.enumsByFile = index;
		}
		var found = index.get(path);
		// What a file's enums are is a read of each of them, whichever unit built the index.
		if (recorder != null && found != null)
			for (entry in found)
				recorder.read(FactAspect.Members, entry.name);
		return found == null ? noEnums : found;
	}

	/**
	 * The enum abstracts declared in the file at `path`. A bare value name with no expected type resolves
	 * against them, its own abstract's and the imported ones (which name resolution qualifies), as in Haxe.
	 */
	public function enumAbstractsInFile(path:String, sessionEnumAbstractDecls:DeclarationTable<AstAbstract>,
			isLazy:Bool, recorder:Null<DeclarationReads>):std.collections.ReadonlyArray<AstAbstract> {
		if (isLazy) {
			var found:Null<Array<AstAbstract>> = null;
			for (declaration in sessionEnumAbstractDecls.loadedEntries())
				if (declaration.span.file.path == path) {
					if (found == null)
						found = [];
					found.push(declaration);
				}
			if (recorder != null && found != null)
				for (declaration in found)
					recorder.read(FactAspect.Members, declaration.name);
			return found == null ? [] : found;
		}
		var index = enumAbstractsByFile;
		if (index == null) {
			index = [];
			for (declaration in sessionEnumAbstractDecls.withoutReads()) {
				var filePath = declaration.span.file.path,
					entries = index.get(filePath);
				if (entries == null) {
					entries = [];
					index.set(filePath, entries);
				}
				entries.push(declaration);
			}
			enumAbstractsByFile = index;
			var sem = boundSemantic;
			if (sem != null)
				sem.enumAbstractsByFile = index;
		}
		var found = index.get(path);
		// What a file's enum abstracts are is a read of each of them, whichever unit built the index.
		if (recorder != null && found != null)
			for (declaration in found)
				recorder.read(FactAspect.Members, declaration.name);
		if (found == null)
			return [];
		return found;
	}

	/** `@:pure` on a function, or on the class of a static method, promises no observable writes. */
	public function isPureCall(name:String, sessionSignatures:DeclarationTable<AstFunction>,
			sessionClassDecls:DeclarationTable<AstClass>, recorder:Null<DeclarationReads>):Bool {
		var answer = inferredPureFunctions.exists(name) || isAnnotatedPure(name, sessionSignatures, sessionClassDecls);
		if (recorder != null)
			recorder.read(FactAspect.Purity, name);
		return answer;
	}

	/** A value method can have global effects without writing its receiver. */
	public function isReadOnlyReceiver(name:String, recorder:Null<DeclarationReads>):Bool {
		var key = ReceiverMutationInference.PREFIX + name,
			answer = inferredPureFunctions.exists(key);
		if (recorder != null)
			recorder.read(FactAspect.Purity, key);
		return answer;
	}

	/** Whether a call to `name` was typed as never returning; recorded the same way as `isPureCall`. */
	public function isNoReturnCall(name:String, recorder:Null<DeclarationReads>):Bool {
		var answer = noReturnFunctions.exists(name);
		if (recorder != null)
			recorder.read(FactAspect.NoReturn, name);
		return answer;
	}

	/** Annotated functions and read-only compiler intrinsics; the inference seeds from these. */
	public function isAnnotatedPure(name:String, sessionSignatures:DeclarationTable<AstFunction>,
			sessionClassDecls:DeclarationTable<AstClass>):Bool
		return name.startsWith(FlagsGenerator.PREFIX)
			|| name.startsWith(RawEnumGenerator.PREFIX) || CompilerIntrinsics.isPure(name)
			|| DiffIntrinsics.isConstant(name) || hasPureAnnotation(name, sessionSignatures, sessionClassDecls);

	public function hasPureAnnotation(name:String, sessionSignatures:DeclarationTable<AstFunction>,
			sessionClassDecls:DeclarationTable<AstClass>):Bool {
		var fn = sessionSignatures.entry(name);
		if (fn == null)
			return false;
		if (PurityAnnotations.hasPureMetadata(fn.metadata))
			return true;
		var path = compiler.core.QualifiedName.parent(name);
		if (path == null || !fn.isStatic)
			return false;
		var owner = sessionClassDecls.entry(path);
		return owner != null && PurityAnnotations.hasPureMetadata(owner.metadata);
	}

	/**
	 * Takes the pure functions as already inferred, over the program this environment describes, and the tables of the inference
	 * that found them (`ProgramFacts.inference`); `check` (`--check-reuse`) compares those with tables made from the declarations.
	 */
	public function usePureFunctions(known:Map<String, Bool>, @:escaping inference:Null<() -> Null<PurityTables>>,
			check:Bool):Void {
		var sem = boundSemantic;
		sharedPurityTables = (!check && sem != null) ? sem.fastPurityTables : null;
		programInference = inference;
		checkPurityTables = check;
		inferredPureFunctions = known;
	}

	public function inferPureFunctions(names:PurityNames):Void {
		sharedPurityTables = null;
		programInference = null;
		inferredPureFunctions = PurityInference.infer(signatures.withoutReads(), classDecls.withoutReads(),
			declarations.abstracts.withoutReads(), declarations.aliases.withoutReads(), enumDecls.withoutReads(),
			names);
	}

	/**
	 * Builds a session-local `PurityInference` reusing `sharedPurityTables` when already built (including on parallel workers).
	 */
	public function createLocalPurity(sessionSignatures:DeclarationTable<AstFunction>,
			sessionClassDecls:DeclarationTable<AstClass>, sessionEnumDecls:DeclarationTable<AstEnum>,
			names:PurityNames):PurityInference {
		var shared = sharedPurityTables;
		if (shared != null)
			return PurityInference.createLocal(sessionSignatures, sessionClassDecls, names, shared);
		var program = programInference, tables = program == null ? null : program();
		programInference = null;
		var inference = tables != null ? PurityInference.createLocal(sessionSignatures, sessionClassDecls, names,
			tables) : PurityInference.create(sessionSignatures.withoutReads(), sessionClassDecls.withoutReads(),
			sessionEnumDecls.withoutReads(), names);
		if (tables != null && checkPurityTables) {
			var different = PurityInference.differentTable(inference,
				PurityInference.create(sessionSignatures.withoutReads(), sessionClassDecls.withoutReads(),
				sessionEnumDecls.withoutReads(), names));
			if (different != null)
				throw new InternalError('--check-reuse: the program purity\'s $different are not those the typed declarations give');
		}
		sharedPurityTables = inference.indexes();
		var sem = boundSemantic;
		if (sem != null)
			sem.fastPurityTables = sharedPurityTables;
		return inference;
	}

	/**
	 * Helper `helper` as the last build made it, placed at `span` (`helperSpan`), or null when it is made again. Its origin is its
	 * subject's (`HelperRequests.subjectOrigin`), whichever code asks for it, so no requester decides whether it is kept.
	 */
	public function keptHelper(helper:String, span:SourceSpan):Null<TypedFunction> {
		var kept = keptHelpers == null ? null : keptHelpers.get(helper);
		return kept == null || !samePlace(kept.span, span) ? null : kept;
	}

	/**
	 * Whether two spans are the same place of the same file, or the same compiler-owned place. A kept helper read where its
	 * declaration is (`FactAspect.Location`), which held, so a later parse of the file has the same text and line there.
	 */
	static function samePlace(left:SourceSpan, right:SourceSpan):Bool {
		if (left.start != right.start || left.end != right.end)
			return false;
		var reason = left.generatedReason;
		return reason == right.generatedReason && left.file.path == right.file.path;
	}

	public function isPayloadEnumKey(key:CompilerType, sessionEnumDecls:DeclarationTable<AstEnum>):Bool {
		var id = enumKeyId(key);
		if (id == null)
			return false;
		var declaration = sessionEnumDecls.getById(id.symbol);
		if (declaration == null)
			return false;
		for (constructor in declaration.cases)
			if (constructor.params.length > 0)
				return true;
		return false;
	}

	public function specializedMapKey(key:CompilerType, sessionEnumDecls:DeclarationTable<AstEnum>):CompilerType
		return isPayloadEnumKey(key, sessionEnumDecls) ? key : RuntimeType.specializedMapKey(key);

	static function enumKeyId(type:CompilerType):Null<DeclarationId> {
		return switch type {
			case TAbstract(_, _, representation): enumKeyId(representation);
			case TInstance(NominalKind.Enum, name, _): name;
			default: null;
		};
	}
}
