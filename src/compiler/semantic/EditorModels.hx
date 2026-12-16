package compiler.semantic;

import compiler.core.CancellationToken;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceFile;
import compiler.modules.ModuleState;
import compiler.query.QueryDatabase;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import compiler.syntax.TokenTable;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedProgram;

/** What `EditorModels` keeps of one module: a model of its declarations, and once a query read it, of its uses. */
private class EditorModel {
	/** The syntax tree the model is of: the module's (`ModuleState.ast`), or `parsed` from its text when the session kept none. */
	public final program:AstProgram;

	public final source:SourceFile;

	/** The tokens of the parse made here, which the module's full model takes instead of lexing again; null for the module's tree. */
	public final tokens:Null<TokenTable>;

	public var model:SemanticModel;

	/** Whether `model` has the module's tokens: its uses, not only its declarations (`EditorModels.full`). */
	public var full = false;

	/**
	 * The input revision whose typing `model` holds the signatures and inferred types of: -1 for none, -2 for a typing since
	 * replaced (`EditorModels.recover`).
	 */
	public var typedAt = -1;

	/** The typed bodies a full model has not indexed yet: a query indexes the one it reads (`LanguageService.ensureBodiesIndexed`). */
	public final unindexed:Map<String, Bool> = [];

	/** The typed functions `model` was indexed from, by name: the module's, or those a failed typing left (`EditorModels.recover`). */
	public final bodies:Map<String, TypedFunction> = [];

	public function new(program:AstProgram, source:SourceFile, tokens:Null<TokenTable>, model:SemanticModel) {
		this.program = program;
		this.source = source;
		this.tokens = tokens;
		this.model = model;
	}
}

/**
 * The semantic models an editor reads, made on demand in a session whose builds make none (ADR 0003 decision 9): `haxeon check`
 * types without them (`AnalysisRequest.indexSemantics` off) and keeps no tokens, and the language server asks that session what one
 * file's typing answers and what reads the program (`CompilerServerProtocol.Query`, `EditorQueryKind`). A model is made from the
 * session's syntax tree and typed program for the module a query reads, not for the program: what the workspace scans of every
 * module (its declarations, for name resolution, members and importable symbols) is a model without tokens, and a module's typed
 * signatures are indexed only once a query asks for one. A module the query is in gets its tokens again (`full`), with its type
 * references, and its typed bodies are indexed one at a time, as a query reaches them; a query that reads every body
 * (references, rename, calls) makes that model for each of the program's own modules.
 *
 * The models are this cache's, never the modules' (`ModuleState.semanticModel` stays null), so a check or build after a query
 * runs as it would have without it and stores nothing of it. A model is of the syntax tree it was made from, and of the typing of
 * one input revision for what it says of types: an edit or an overlay (`CompilerSession.withOverlays`) moves the revision, and the
 * typed part is made again when read. Off until an editor queries the session (`enable`): a session no editor reads makes and
 * keeps none.
 */
@:nullSafety(Strict)
class EditorModels {
	/** Whether models are made on demand: from an editor's first query of the session until the session is reset. */
	public var enabled(default, null) = false;

	final queries:QueryDatabase;
	final entries:Map<String, EditorModel> = [];
	var defines:Map<String, String> = [];

	/** What a failed typing at input revision `recoveredAt` typed (`recover`), which the models of its modules index. */
	var recovered:Array<TypedFunction> = [];

	var recoveredAt = -1;

	public function new(queries:QueryDatabase)
		this.queries = queries;

	/** Makes models on demand from now on, lexing and parsing under `defines` (the session's, `Compiler.defines`). */
	public function enable(defines:Map<String, String>):Void {
		if (enabled && sameDefines(this.defines, defines))
			return;
		entries.clear();
		this.defines = defines.copy();
		enabled = true;
	}

	/**
	 * Records what the session's last typing typed before it failed (`TypingFailure.typed` and `partial`, kept for the editor by
	 * `AnalysisRequest.readsBodies`), or none when it succeeded: a failed typing leaves the modules' units as they were, typed
	 * from other text, so a model of a module it changed indexes these in their place.
	 */
	public function recover(typed:Array<TypedFunction>):Void {
		if (recoveredAt == queries.inputRevision && recovered.length == typed.length)
			return;
		recovered = typed;
		recoveredAt = queries.inputRevision;
		// What the models indexed of the typing is made again from these.
		for (entry in entries)
			entry.typedAt = entry.typedAt >= 0 ? -2 : entry.typedAt;
	}

	/** How many modules have a model, and how many of those a full one: what the editor's queries keep in the session. */
	public function counts():{models:Int, full:Int} {
		var models = 0, full = 0;
		for (entry in entries) {
			models++;
			if (entry.full)
				full++;
		}
		return {models: models, full: full};
	}

	/**
	 * The model of `state`'s declarations, for the workspace's scans: made from its syntax tree without tokens, so it has its symbols
	 * and declared signatures but binds no use. Null when models are off, or for a module whose text does not parse.
	 */
	public function declared(state:ModuleState):Null<SemanticModel> {
		var entry = entry(state);
		return entry == null ? null : entry.model;
	}

	/**
	 * The model of `state` with the signatures and inferred types its typing gave its functions and fields, indexed against
	 * `workspace`, for a query that describes a declaration of it (`SemanticWorkspace.indexedSignature`).
	 */
	public function typed(state:ModuleState, workspace:SemanticWorkspace):Null<SemanticModel> {
		var entry = entry(state);
		if (entry == null)
			return null;
		if (entry.typedAt != queries.inputRevision) {
			if (entry.typedAt != -1)
				entry = rebuilt(state, entry.full, workspace);
			if (entry != null)
				indexTyped(entry, state, workspace);
		}
		return entry == null ? null : entry.model;
	}

	/**
	 * The model of `state` with its tokens: its type references bound, its typed signatures indexed, and its typed bodies left for
	 * `unindexedBodies`, for a query in the module (hover, completion, definition).
	 */
	public function full(state:ModuleState, workspace:SemanticWorkspace, ?token:CancellationToken):Null<SemanticModel> {
		var entry = entry(state);
		if (entry == null)
			return null;
		if (!entry.full || entry.typedAt != queries.inputRevision) {
			entry = rebuilt(state, true, workspace, token);
			if (entry != null)
				indexTyped(entry, state, workspace);
		}
		return entry == null ? null : entry.model;
	}

	/** The typed bodies of `state`'s full model not indexed yet, which a query indexes as it reaches them; null without one. */
	public function unindexedBodies(state:ModuleState):Null<Map<String, Bool>> {
		var entry = entry(state);
		return entry == null || !entry.full || entry.typedAt != queries.inputRevision ? null : entry.unindexed;
	}

	/** The typed function `name` of `state` its model reads (`unindexedBodies`), or null. */
	public function body(state:ModuleState, name:String):Null<TypedFunction> {
		var entry = entry(state);
		return entry == null ? null : entry.bodies.get(name);
	}

	/** The entry of `state` for its current syntax, made as a declarations model when it has none. */
	function entry(state:ModuleState):Null<EditorModel> {
		if (!enabled)
			return null;
		var known = entries.get(state.name), ast = state.ast;
		if (known != null
			&& (ast != null ? known.program == ast : known.tokens != null && known.source == state.source))
			return known;
		entries.remove(state.name);
		return rebuilt(state, false, null);
	}

	/**
	 * A new entry for `state`: of its syntax tree, or of a parse of its text, as the language server recovers a module's syntax,
	 * where the session kept none (one a query store restored); `full` with its tokens and type references.
	 */
	function rebuilt(state:ModuleState, full:Bool, workspace:Null<SemanticWorkspace>,
			?token:CancellationToken):Null<EditorModel> {
		entries.remove(state.name);
		var kept = state.ast, parsedTokens:Null<TokenTable> = null;
		var program:AstProgram;
		if (kept != null) {
			program = kept;
		} else {
			parsedTokens = try new Lexer(state.source, ConditionalCompilation.process(state.source, defines).text)
				.tokenizeTable() catch (_:CompileError) null;
			if (parsedTokens == null)
				return null;
			program = parse(parsedTokens);
		}
		var tokens = !full ? TokenTable.empty : parsedTokens != null ? parsedTokens : new Lexer(state.source,
			ConditionalCompilation.process(state.source, defines).text).tokenizeTable();
		var entry = new EditorModel(program, state.source, parsedTokens,
			new SemanticModel(program, state.source, state.name, state.revision, tokens));
		entry.full = full;
		entries.set(state.name, entry);
		if (full && workspace != null)
			entry.model.index.indexTypeReferences(workspace.resolveTypeSymbolId, token);
		return entry;
	}

	/** `tokens` parsed as the language server parses a buffer: recovering from what does not parse. */
	static function parse(tokens:TokenTable):AstProgram {
		return try new Parser(tokens).parseProgram() catch (_:CompileError)
			new Parser(tokens).parseProgramRecovering().program;
	}

	/**
	 * Indexes what the session's typing at the current input revision gave `state`: each typed function's signature (a full model
	 * leaves its body for a query to index), the signatures inferred for unannotated functions, and each field's initializer.
	 */
	function indexTyped(entry:EditorModel, state:ModuleState, workspace:SemanticWorkspace):Void {
		var index = entry.model.index;
		entry.unindexed.clear();
		entry.bodies.clear();
		// Only a function typed from the module's current text: one typed from other text (a failed typing left the units as they
		// were) has spans into that text.
		for (name => unit in state.units.all) {
			var fn = unit.typed;
			if (fn != null && unit.typedAt == state.revision)
				entry.bodies.set(name, fn);
		}
		if (recoveredAt == queries.inputRevision)
			for (fn in recovered)
				if (fn.span.file.path == state.source.path && fn.span.file.text == state.source.text)
					entry.bodies.set(fn.name, fn);
		for (name => fn in entry.bodies) {
			index.indexTypedSignature(fn, workspace.resolveSymbolId);
			if (entry.full && fn.releasedReaches == null)
				entry.unindexed.set(name, true);
		}
		var record = state.sessionRecord;
		if (record != null)
			for (key => signature in record.inferredSignatures)
				index.recordInferredSignature(key, signature);
		var typed:Null<TypedProgram> = workspace.typedProgram();
		if (typed != null) {
			var owned:Map<String, Bool> = [];
			for (declaration in entry.program.classes)
				owned.set(ModuleCanonicalizer.typePath(state.name, entry.program.packageName, declaration.name,
					declaration.visibility), true);
			for (declaration in typed.classes)
				if (owned.exists(declaration.name))
					for (field in declaration.fields) {
						var initializer = field.initializer;
						if (initializer != null)
							index.indexTypedInitializer(declaration.name + "." + field.name, field.type, initializer,
								workspace.resolveSymbolId, workspace.resolveEnumCaseId);
					}
		}
		entry.typedAt = queries.inputRevision;
	}

	static function sameDefines(left:Map<String, String>, right:Map<String, String>):Bool {
		for (name => value in left)
			if (right.get(name) != value)
				return false;
		for (name in right.keys())
			if (!left.exists(name))
				return false;
		return true;
	}
}
