package compiler.modules;

import compiler.core.Diagnostic;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.ir.model.Ir.IrObject;
import compiler.ir.model.IrFunction;
import compiler.semantic.SemanticModel;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstFunctions;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationTypes.InferredSignature;
import compiler.types.TypedAst.TypedFunction;

/**
 * Incremental artifacts and last-known-good state owned by one source module.
 * Failed edits may update diagnostics but must not replace the last good tree.
 */
class ModuleState {
	public final name:String;
	public var source:SourceFile;

	/**
	 * The text the caller supplied for this module, such as the file as read from disk. It is what an incoming copy of the
	 * file is compared with, and differs from `source.text` when the compiler generates the text it compiles.
	 */
	public var loadedText(default, null):String;

	/** Releases the caller-supplied UTF-16 text on one-shot builds that never compare against a future edit. */
	public function releaseLoadedText():Void
		loadedText = "";

	/** The SHA-256 of `loadedText` once asked for (`loadedDigest`), kept until the caller supplies other text. */
	var loadedTextDigest:Null<String> = null;
	public var revision:Int = 1;
	public var parseVersion:Int = 0;
	public var typeVersion:Int = 0;

	/**
	 * Whether the module is package code: a dependency's (`--dependency-root`) or the standard library's. Its sources change
	 * rarely, so a kept session keeps of it only what other code and the output need, and makes the rest again when it is edited
	 * (docs/design/SERVER_MEMORY.md, step 4). It decides what is kept, never what is built.
	 */
	public var packageCode = false;

	public var tokens = TokenTable.empty;
	public var ast:Null<AstProgram>;
	public var recoveredAst:Null<AstProgram>;
	public var recoveredTokens = TokenTable.empty;
	public var recoveredSemanticModel:Null<SemanticModel>;
	public var semanticModel:Null<SemanticModel>;
	public var lastGoodTokens = TokenTable.empty;
	public var lastGoodAst:Null<AstProgram>;
	public var lastGoodSemanticModel:Null<SemanticModel>;
	public var lastGoodSource:Null<SourceFile>;
	public var lastGoodRevision:Int = 0;
	public var dependencies:Array<String> = [];

	/**
	 * What resolving `dependencies` read of the set of modules besides the modules it found: the names it looked for and did not
	 * find, and the packages it listed, as `pack.*` (`ModuleAnalyzer.resolveSourceDependencies`), each by its key
	 * (`ModuleAnalyzer.resolutionReadKey`). A module that enters or leaves the program under one of these names, or under a
	 * dependency's, makes the resolution stale (`SessionState.moduleSetChanges`).
	 */
	public var resolutionReads:Array<Int> = [];
	public var conditionalDefines:Array<String> = [];
	public var embeddedInputs:Array<compiler.core.EmbeddedText.EmbeddedInput> = [];
	public var diagnostics:Array<Diagnostic> = [];
	public var signatureFingerprints:Map<String, String> = [];
	public var interfaceFingerprints:Map<String, String> = [];
	public var aliasFingerprints:Map<String, String> = [];
	public var enumFingerprints:Map<String, String> = [];
	public var wireFieldFingerprints:Map<String, String> = [];
	public var abstractFingerprints:Map<String, String> = [];
	public var ownerConstraintFingerprints:Map<String, String> = [];
	public var staticFieldFingerprints:Map<String, String> = [];
	public var instanceInitializerFingerprints:Map<String, String> = [];
	public var bodyFingerprints:Map<String, compiler.semantic.BodyFingerprint> = [];

	/**
	 * The type each unannotated declaration of the module was typed with when it was last typed, spelled by `SemanticSignature`: the
	 * recorded answer that the readers of its type (its `DeclarationType` edges) were typed against. `--check-reuse` checks that
	 * a declaration whose type changed had every such reader typed again.
	 */
	public var declarationTypeDigests:Map<String, String> = [];

	/**
	 * The signature each unannotated function of the module was given by its body when it was last typed, by its key
	 * (`DeclarationTypeTable.functionKey`): a warm build gives it to the functions it does not type again, instead of typing their
	 * bodies to read their signatures (`DeclarationTypeTable.seedFunctions`).
	 */
	public var inferredSignatures:Map<String, InferredSignature> = [];

	/**
	 * Typing warnings by the source function or field initializer that raised them (see TypingWarnings). A body typed again
	 * replaces its entry; one an incremental compile reuses keeps it.
	 */
	public var typingWarnings:Map<String, Array<Diagnostic>> = [];

	/**
	 * Warnings about the whole program raised after typing, at this module's declarations (the static initialization order's
	 * loops): every build that generates the program replaces them (`TypingWarnings.publishGeneration`).
	 */
	public var generationWarnings:Array<Diagnostic> = [];

	/** The parser's warnings about this module's source (`Parser.warnings`), replaced each time it is parsed. */
	public var parseWarnings:Array<Diagnostic> = [];

	/** The declarations `@:only` left out of this module for the build's target, replaced each time it is parsed. */
	public var leftOut:Array<compiler.semantic.TargetOnly.LeftOutDeclaration> = [];

	/** The declarations that say `@:noWarning`, read each time the module is parsed; null for none. */
	public var warningSuppressions:Null<compiler.WarningRule.WarningSuppressions> = null;
	public var typedFunctions:Map<String, TypedFunction> = [];

	/**
		The typed functions of `typedFunctions` the analysis left out of the semantic model's index (`AnalysisRequest.indexedBodyModules`),
		which a query over every module indexes first (`LanguageService.indexLeftOutBodies`).
	**/
	public var unindexedBodies:Map<String, Bool> = [];
	public var typedSourceRevisions:Map<String, Int> = [];

	/**
	 * The module's bodies a build typed since they last changed, whether the program kept them or pruned them: demand typing
	 * selects one again only once it changes, and walks past it (docs/design/DEMAND_TYPING.md).
	 */
	public var typedBodies:Map<String, Bool> = [];

	/**
	 * What each body the demand walk scanned references, as that scan found it: a walk that has to know all the program reaches
	 * follows these in place of scanning again, and comparing a changed body's with its new ones tells whether the edit can have
	 * stopped the program reaching a library body (docs/design/DEMAND_TYPING.md).
	 */
	public var bodyReferences:Map<String, compiler.semantic.ScannedDependencies.StoredReferences> = [];


	/** The key path literals each typed function uses; a literal's helpers stay only while one is used. */
	public var keyPathUses:Map<String, Map<String, Bool>> = [];

	/** The structures each unit the module holds met (`ModuleStructures`), or null for none. */
	public var structures:Null<compiler.compilation.ModuleStructures> = null;

	/** Typed functions changed by analysis and awaiting build-time IR lowering. */
	public var pendingIrFunctions:Map<String, Bool> = [];

	public var irFunctions:Map<String, IrFunction> = [];

	/**
	 * The objects each function the module holds made when it was typed (its closures' environments, its captured locals' cells),
	 * by function, or null for none: they are the program's while the function is, and go with it (`FrontendCompilation.programObjects`).
	 */
	public var madeObjects:Null<Map<String, Array<IrObject>>> = null;

	/**
	 * What the publication's whole-program questions read of `typedFunctions` and `irFunctions` (`ModuleFunctionEdges`), or null
	 * until they are asked: whoever changes a function of either marks it (`ModuleFunctionEdges.changed`).
	 */
	public var functionEdges:Null<compiler.compilation.ModuleFunctionEdges> = null;

	public var dirty:Bool = true;
	public var canonicalFunctions:Array<AstFunction> = [];
	public var canonicalAllFunctions:Array<AstFunction> = [];

	/** The module-namespace uses of the module's canonical code (AliasTable.ModuleNamespaceUse), and of its functions alone. */
	public var canonicalNamespaceUses:Array<compiler.semantic.AliasTable.ModuleNamespaceUse> = [];

	public var canonicalFunctionNamespaceUses:Array<compiler.semantic.AliasTable.ModuleNamespaceUse> = [];
	public var canonicalProgramFunctions:Array<AstFunction> = [];
	public var canonicalAliases:Array<compiler.syntax.Ast.AstTypeAlias> = [];
	public var canonicalEnums:Array<compiler.syntax.Ast.AstEnum> = [];
	public var canonicalAbstracts:Array<compiler.syntax.Ast.AstAbstract> = [];
	public var canonicalInterfaces:Array<compiler.syntax.Ast.AstInterface> = [];
	public var canonicalClasses:Array<compiler.syntax.Ast.AstClass> = [];

	/** The constructor functions of the module's classes, `Class.new`, of the classes that have one: a declaration fact that outlives the syntax. */
	public var canonicalConstructors:Array<String> = [];
	public var canonicalGeneratedFunctions:Array<String> = [];
	public var canonicalRevision:Int = 0;
	public var canonicalEntry:String = "";
	/** The revision of the alias universe the module was canonicalized against (`SessionState.aliasUniverseRevision`). */
	public var canonicalAliasRevision:Int = -1;

	/**
	 * What the module's canonical declarations were resolved in, besides their own text (`SemanticAssembly.scopeKey`): the names
	 * every module sees and the module's imports and declarations.
	 */
	public var canonicalScope:String = "";

	/**
	 * The prints of the module's declarations as the declaration facts last took them (`DeclarationPrints`): what its next
	 * canonical declarations are compared with. Null until it is first canonicalized; kept when its syntax is released.
	 */
	public var declarationPrints:Null<compiler.semantic.DeclarationPrints.ModulePrints> = null;

	/**
	 * The key of the static extensions the module's bodies were typed with (`StaticExtensionTable.keyOfModule`): when it changes,
	 * they are typed again, since a call may resolve to another extension.
	 */
	public var staticExtensionKey:String = "";

	/**
	 * Releases the bodies this module owns (docs/adr/0038): those of its parses and of its canonical declarations, which the
	 * semantic assembly and the semantic program share. A later read of one is an internal error.
	 */
	public function releaseBodies():Void {
		for (program in [ast, recoveredAst, lastGoodAst])
			if (program != null)
				AstFunctions.releaseBodies(program);
		for (functions in [canonicalFunctions, canonicalAllFunctions, canonicalProgramFunctions])
			for (fn in functions)
				fn.body.release();
		AstFunctions.releaseDeclared([], canonicalClasses, canonicalInterfaces, canonicalEnums, canonicalAbstracts);
	}

	/** Releases the declaration-level expressions of this module's canonical declarations once typing no longer needs them. */
	public function releaseExpressions():Void {
		for (functions in [canonicalFunctions, canonicalAllFunctions, canonicalProgramFunctions])
			for (fn in functions)
				AstFunctions.releaseFunctionExpressions(fn);
		AstFunctions.releaseDeclaredExpressions([], canonicalClasses, canonicalInterfaces, canonicalEnums,
			canonicalAbstracts, canonicalAliases);
	}

	public function new(name, source) {
		this.name = name;
		this.source = source;
		this.loadedText = source.text;
	}

	public function parsedAst():AstProgram {
		var result = ast;
		if (result == null)
			throw new InternalError('Module "$name" has not been parsed');
		return result;
	}

	/** The module's tokens, or null once they were released (package code keeps none after its parse). */
	public function keptTokens():Null<TokenTable>
		return tokens == TokenTable.empty ? null : tokens;

	/** The caller supplied new text for the module. */
	public function update(source:SourceFile):Void {
		loadedText = source.text;
		loadedTextDigest = null;
		render(source);
	}

	/** The SHA-256 of the text the caller supplied, as lowercase hex: made once per text, as every build reports it. */
	public function loadedDigest():String {
		var known = loadedTextDigest;
		if (known == null)
			loadedTextDigest = known = portable.ContentDigest.makeHex(haxe.io.Bytes.ofString(loadedText));
		return known;
	}

	/** The compiler replaces the text it compiles; the text the caller supplied stays as it was. */
	public function render(source:SourceFile):Void {
		this.source = source;
		revision++;
		tokens = TokenTable.empty;
		ast = null;
		recoveredAst = null;
		recoveredTokens = TokenTable.empty;
		recoveredSemanticModel = null;
		semanticModel = null;
		diagnostics = [];
		dirty = true;
	}

	public function copy():ModuleState {
		var result = new ModuleState(name, source);
		result.loadedText = loadedText;
		result.loadedTextDigest = loadedTextDigest;
		result.revision = revision;
		result.parseVersion = parseVersion;
		result.typeVersion = typeVersion;
		result.packageCode = packageCode;
		result.tokens = tokens;
		result.ast = ast;
		result.recoveredAst = recoveredAst;
		result.recoveredTokens = recoveredTokens;
		result.recoveredSemanticModel = recoveredSemanticModel;
		result.semanticModel = semanticModel;
		result.lastGoodTokens = lastGoodTokens;
		result.lastGoodAst = lastGoodAst;
		result.lastGoodSemanticModel = lastGoodSemanticModel;
		result.lastGoodSource = lastGoodSource;
		result.lastGoodRevision = lastGoodRevision;
		result.dependencies = dependencies.copy();
		result.resolutionReads = resolutionReads;
		result.conditionalDefines = conditionalDefines.copy();
		result.embeddedInputs = embeddedInputs.copy();
		result.diagnostics = diagnostics.copy();
		result.typingWarnings = [for (key => warnings in typingWarnings) key => warnings.copy()];
		result.generationWarnings = generationWarnings.copy();
		result.parseWarnings = parseWarnings;
		result.leftOut = leftOut;
		result.warningSuppressions = warningSuppressions;
		result.signatureFingerprints = copyMap(signatureFingerprints);
		result.interfaceFingerprints = copyMap(interfaceFingerprints);
		result.aliasFingerprints = copyMap(aliasFingerprints);
		result.enumFingerprints = copyMap(enumFingerprints);
		result.wireFieldFingerprints = copyMap(wireFieldFingerprints);
		result.abstractFingerprints = copyMap(abstractFingerprints);
		result.ownerConstraintFingerprints = copyMap(ownerConstraintFingerprints);
		result.staticFieldFingerprints = copyMap(staticFieldFingerprints);
		result.instanceInitializerFingerprints = copyMap(instanceInitializerFingerprints);
		result.bodyFingerprints = copyMap(bodyFingerprints);
		result.declarationTypeDigests = copyMap(declarationTypeDigests);
		result.inferredSignatures = copyMap(inferredSignatures);
		result.typedFunctions = copyMap(typedFunctions);
		result.unindexedBodies = copyMap(unindexedBodies);
		result.typedSourceRevisions = copyMap(typedSourceRevisions);
		result.typedBodies = copyMap(typedBodies);
		result.bodyReferences = copyMap(bodyReferences);
		result.keyPathUses = copyNestedMap(keyPathUses);
		result.structures = structures == null ? null : structures.copy();
		result.pendingIrFunctions = copyMap(pendingIrFunctions);
		result.irFunctions = copyMap(irFunctions);
		result.madeObjects = madeObjects == null ? null : copyMap(madeObjects);
		result.functionEdges = functionEdges == null ? null : functionEdges.copy();
		result.dirty = dirty;
		result.canonicalFunctions = canonicalFunctions;
		result.canonicalAllFunctions = canonicalAllFunctions;
		result.canonicalNamespaceUses = canonicalNamespaceUses;
		result.canonicalFunctionNamespaceUses = canonicalFunctionNamespaceUses;
		result.canonicalProgramFunctions = canonicalProgramFunctions;
		result.canonicalAliases = canonicalAliases;
		result.canonicalEnums = canonicalEnums;
		result.canonicalAbstracts = canonicalAbstracts;
		result.canonicalInterfaces = canonicalInterfaces;
		result.canonicalClasses = canonicalClasses;
		result.canonicalConstructors = canonicalConstructors;
		result.canonicalGeneratedFunctions = canonicalGeneratedFunctions;
		result.canonicalRevision = canonicalRevision;
		result.canonicalEntry = canonicalEntry;
		result.canonicalAliasRevision = canonicalAliasRevision;
		result.canonicalScope = canonicalScope;
		result.declarationPrints = declarationPrints;
		result.staticExtensionKey = staticExtensionKey;
		return result;
	}

	static function copyMap<T>(source:Map<String, T>):Map<String, T> {
		var result:Map<String, T> = [];
		for (name => value in source)
			result.set(name, value);
		return result;
	}

	static function copyNestedMap<T>(source:Map<String, Map<String, T>>):Map<String, Map<String, T>> {
		var result:Map<String, Map<String, T>> = [];
		for (name => record in source)
			result.set(name, copyMap(record));
		return result;
	}
}
