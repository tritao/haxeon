package compiler.modules;

import compiler.core.Diagnostic;
import compiler.core.InternalError;
import compiler.core.Source.SourceFile;
import compiler.semantic.SemanticModel;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.AstFunctions;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationTypes.InferredSignature;

/**
 * Incremental artifacts and last-known-good state owned by one source module.
 * Failed edits may update diagnostics but must not replace the last good tree.
 */
@:nullSafety(Strict)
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

	/**
	 * The syntax errors of the source when `ast` is what the parser repaired of it (`AnalysisRequest.repairsSyntax`): an analysis
	 * that parsed the module so fails with them. Empty for a module that parses.
	 */
	public var syntaxRepairs:Array<Diagnostic> = [];
	public var recoveredAst:Null<AstProgram>;
	public var recoveredTokens = TokenTable.empty;
	public var recoveredSemanticModel:Null<SemanticModel>;
	public var semanticModel:Null<SemanticModel>;
	public var lastGoodTokens = TokenTable.empty;
	public var lastGoodAst:Null<AstProgram>;
	public var lastGoodSemanticModel:Null<SemanticModel>;
	public var lastGoodRevision:Int = 0;
	public var dependencies:Array<String> = [];

	/** The module's persisted syntactic outline (`ModuleOutline`), kept past syntax release for `StoredModules`. */
	public var outline:Null<ModuleOutline> = null;

	/** The module's persisted source declaration headers (`ModuleTypedDeclarations`), restored by `StoredModules`. */
	public var typedDeclarations:Null<compiler.types.TypedDeclarations.ModuleTypedDeclarations> = null;

	public var conditionalDefines:Array<String> = [];
	public var embeddedInputs:Array<compiler.core.EmbeddedText.EmbeddedInput> = [];
	public var diagnostics:Array<Diagnostic> = [];

	/**
	 * What a kept session records of this module for its next build (`ModuleSessionRecord`): null in a compile that keeps no session,
	 * which never writes one. Made by `SessionScope.moduleRecord` or restored from a query store (`StoredModules`).
	 */
	public var sessionRecord(default, null):Null<ModuleSessionRecord> = null;

	/** The session's record of this module, made when first written; only the session scope and a store's restore write one. */
	@:allow(compiler.compilation.SessionScope)
	@:allow(compiler.modules.StoredModules)
	function writableSessionRecord():ModuleSessionRecord {
		var record = sessionRecord;
		if (record == null)
			sessionRecord = record = new ModuleSessionRecord();
		return record;
	}

	/** The signature the module's last typing gave unannotated function `key` (`ModuleSessionRecord.inferredSignatures`). */
	public function inferredSignature(key:String):Null<InferredSignature> {
		var record = sessionRecord;
		return record == null ? null : record.inferredSignatures.get(key);
	}

	/** The references the last kept scan of body `name` found (`ModuleSessionRecord.bodyReferences`). */
	public function bodyReferencesOf(name:String):Null<compiler.semantic.ScannedDependencies.StoredReferences> {
		var record = sessionRecord;
		return record == null ? null : record.bodyReferences.get(name);
	}

	static final EMPTY_RESOLUTION_READS:Array<Int> = [];

	/** The structures each unit the module holds met (`ModuleSessionRecord.structures`), or null for none. */
	public function structures():Null<compiler.compilation.ModuleStructures> {
		var record = sessionRecord;
		return record == null ? null : record.structures;
	}

	/** What the module's canonical declarations were resolved in (`ModuleSessionRecord.canonicalScope`), or `""`. */
	public function canonicalScope():String {
		var record = sessionRecord;
		return record == null ? "" : record.canonicalScope;
	}

	/** The key of the static extensions the module's bodies were typed with (`ModuleSessionRecord.staticExtensionKey`), or `""`. */
	public function staticExtensionKey():String {
		var record = sessionRecord;
		return record == null ? "" : record.staticExtensionKey;
	}

	/** What resolving `dependencies` read of the set of modules (`ModuleSessionRecord.resolutionReads`). */
	public function resolutionReads():Array<Int> {
		var record = sessionRecord;
		return record == null ? EMPTY_RESOLUTION_READS : record.resolutionReads;
	}

	/** Whether the module has any typed functions left out of the semantic model's index (`ModuleSessionRecord.unindexedBodies`). */
	public function hasUnindexedBodies():Bool {
		var record = sessionRecord;
		return record != null && record.unindexedBodies != null && !compiler.core.Maps.isEmpty(record.unindexedBodies);
	}

	/** The typed functions left out of the semantic model's index (`ModuleSessionRecord.unindexedBodies`), or null for none. */
	public function unindexedBodies():Null<Map<String, Bool>> {
		var record = sessionRecord;
		return record == null ? null : record.unindexedBodies;
	}

	/** Removes `name` from `ModuleSessionRecord.unindexedBodies` when present. */
	public function removeUnindexedBody(name:String):Void {
		var record = sessionRecord;
		if (record != null && record.unindexedBodies != null)
			record.unindexedBodies.remove(name);
	}

	/** Clears `ModuleSessionRecord.unindexedBodies` when present. */
	public function clearUnindexedBodies():Void {
		var record = sessionRecord;
		if (record != null && record.unindexedBodies != null)
			record.unindexedBodies = null;
	}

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
	/** The functions the module holds, each with what typing and IR generation made of it. */
	public var units = new ModuleUnits();

	public var canonicalAllFunctions:Array<AstFunction> = [];

	/** The module-namespace uses of the module's canonical code (AliasTable.ModuleNamespaceUse). */
	public var canonicalNamespaceUses:Array<compiler.semantic.AliasTable.ModuleNamespaceUse> = [];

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
	 * Releases the bodies this module owns (docs/adr/0038): those of its parses and of its canonical declarations, which the
	 * semantic assembly and the semantic program share. A later read of one is an internal error.
	 */
	public function releaseBodies():Void {
		for (program in [ast, recoveredAst, lastGoodAst])
			if (program != null)
				AstFunctions.releaseBodies(program);
		for (functions in [canonicalAllFunctions, canonicalProgramFunctions])
			for (fn in functions)
				fn.body.release();
		AstFunctions.releaseDeclared([], canonicalClasses, canonicalInterfaces, canonicalEnums, canonicalAbstracts);
	}

	/** Releases the declaration-level expressions of this module's canonical declarations once typing no longer needs them. */
	public function releaseExpressions():Void {
		for (functions in [canonicalAllFunctions, canonicalProgramFunctions])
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

	/**
	 * Whether a source file is behind the module. Two kinds of module have none: an editor's placeholder for a module that does not
	 * exist (`ModuleReachability.isPlaceholder`) and the shared helper module (`SharedHelperModule`). Editors neither list them, nor
	 * read or report on them.
	 */
	public function isSourceFile():Bool
		return name != SharedHelperModule.NAME && !ModuleReachability.isPlaceholderPath(source.path);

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

	/** Records the current parse and revision as the module's last-known-good state. */
	public function commitLastGood():Void {
		lastGoodTokens = tokens;
		lastGoodAst = ast;
		lastGoodSemanticModel = semanticModel;
		lastGoodRevision = revision;
	}

	/** Clears the current and recovered parse state while leaving last-known-good intact. */
	function clearParsed():Void {
		tokens = TokenTable.empty;
		ast = null;
		syntaxRepairs = [];
		recoveredAst = null;
		recoveredTokens = TokenTable.empty;
		recoveredSemanticModel = null;
		semanticModel = null;
	}

	/** Releases all raw tokens, syntax trees and semantic models (current, recovered and last-known-good). */
	public function releaseParses():Void {
		clearParsed();
		lastGoodTokens = TokenTable.empty;
		lastGoodAst = null;
		lastGoodSemanticModel = null;
	}

	/** Releases canonical declarations and resets canonicalization state so a later pass starts over. */
	public function releaseCanonical():Void {
		canonicalAllFunctions = [];
		canonicalProgramFunctions = [];
		canonicalAliases = [];
		canonicalEnums = [];
		canonicalAbstracts = [];
		canonicalInterfaces = [];
		canonicalClasses = [];
		canonicalNamespaceUses = [];
		// Nothing canonical is left to reuse: a later canonicalization starts over.
		canonicalRevision = -1;
		var record = sessionRecord;
		if (record != null && record.structures != null)
			record.structures.clearCached();
	}

	/** The compiler replaces the text it compiles; the text the caller supplied stays as it was. */
	public function render(source:SourceFile):Void {
		this.source = source;
		revision++;
		clearParsed();
		diagnostics = [];
		outline = null;
		typedDeclarations = null;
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
		result.syntaxRepairs = syntaxRepairs;
		result.recoveredAst = recoveredAst;
		result.recoveredTokens = recoveredTokens;
		result.recoveredSemanticModel = recoveredSemanticModel;
		result.semanticModel = semanticModel;
		result.lastGoodTokens = lastGoodTokens;
		result.lastGoodAst = lastGoodAst;
		result.lastGoodSemanticModel = lastGoodSemanticModel;
		result.lastGoodRevision = lastGoodRevision;
		result.dependencies = dependencies.copy();
		result.outline = outline;
		result.typedDeclarations = typedDeclarations;
		result.conditionalDefines = conditionalDefines.copy();
		result.embeddedInputs = embeddedInputs.copy();
		result.diagnostics = diagnostics.copy();
		result.typingWarnings = [for (key => warnings in typingWarnings) key => warnings.copy()];
		result.generationWarnings = generationWarnings.copy();
		result.parseWarnings = parseWarnings;
		result.leftOut = leftOut;
		result.warningSuppressions = warningSuppressions;
		var record = sessionRecord;
		result.sessionRecord = record == null ? null : record.copy();
		result.units = units.copy();
		result.canonicalAllFunctions = canonicalAllFunctions;
		result.canonicalNamespaceUses = canonicalNamespaceUses;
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
		return result;
	}
}
