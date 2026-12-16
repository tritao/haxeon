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
import compiler.types.DeclarationTypes.InferredSignature;
import compiler.types.TypedAst.TypedField;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedProgram;

/**
 * What a model indexed of its module's typing (`EditorModels.typingOf`), besides what the workspace resolved its names to
 * (`SemanticResolutions`): a model indexed from the same typing is kept across input revisions while those resolve as they did.
 * Compared by identity: a typing of the module's functions or fields makes new ones, and one that leaves them as they were (an
 * unsaved buffer of another module none of them reads) keeps them.
 */
private class EditorTyping {
	/** The typed functions the model is indexed from, by name: the module's, or those a failed typing left (`EditorModels.recover`). */
	public final bodies:Map<String, TypedFunction> = [];

	/** The functions of `bodies` whose typed body was let go (`TypedFunction.releasedReaches`) when read: their signatures alone. */
	public final released:Map<String, Bool> = [];

	/** The signatures typing gave the module's unannotated functions (`ModuleSessionRecord.inferredSignatures`). */
	public final inferred:Map<String, InferredSignature> = [];

	/** The typed fields of the module's classes that have an initializer, each with its class's name, in the typed program's order. */
	public final initializers:Array<{owner:String, field:TypedField}> = [];

	public function new() {}

	public function same(other:EditorTyping):Bool {
		if (!sameValues(bodies, other.bodies) || !sameValues(released, other.released)
			|| !sameValues(inferred, other.inferred) || initializers.length != other.initializers.length)
			return false;
		for (index in 0...initializers.length) {
			var mine = initializers[index], theirs = other.initializers[index];
			if (mine.owner != theirs.owner || mine.field != theirs.field)
				return false;
		}
		return true;
	}

	static function sameValues<T>(left:Map<String, T>, right:Map<String, T>):Bool {
		var count = 0;
		for (key => value in left) {
			if (!right.exists(key) || right.get(key) != value)
				return false;
			count++;
		}
		for (_ in right)
			count--;
		return count == 0;
	}
}

/** What `EditorModels` keeps of one module: a model of its declarations, and once a query read it, of its uses. */
private class EditorModel {
	/** The syntax tree the model is of: the module's (`ModuleState.ast`), or `parsed` from its text when the session kept none. */
	public final program:AstProgram;

	/** Whether `program` is the parse made here of `source`, for a module the session kept no tree of. */
	public final parsed:Bool;

	public final source:SourceFile;

	/**
	 * The tokens lexed here from `source`: the parse's, or a full model's; null before either. They are of the text alone, so a
	 * model made again of the same text (a typing of another input revision moved the module's model) takes them instead of
	 * lexing again, and binds what it reads of them anew.
	 */
	public final lexed:Null<TokenTable>;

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

	/** What `model` indexed of the module's typing, or null before it indexed any (`typedAt` -1). */
	public var typing:Null<EditorTyping> = null;

	public function new(program:AstProgram, parsed:Bool, source:SourceFile, lexed:Null<TokenTable>,
			model:SemanticModel) {
		this.program = program;
		this.parsed = parsed;
		this.source = source;
		this.lexed = lexed;
		this.model = model;
		model.index.keepResolutions();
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
 * one input revision for what it says of types: an edit or an overlay (`CompilerSession.withOverlays`) moves the revision. A model
 * read at another revision is kept while what it was indexed from is: its module's syntax tree and text (its `SourceFile`, which
 * an edit, an overlay and its restoring replace), the typed functions, inferred signatures and field initializers its typing gave
 * the module (`EditorTyping`), and what each name it read resolves to in the workspace (`SemanticResolutions`), so an unsaved
 * buffer another module's uses resolve into (a moved or retyped declaration, an import, a supertype) makes that module's again.
 * Otherwise the model is made again, from the tokens it lexed while its module's text is the same: a request with an unsaved
 * buffer lexes again only the modules whose text it changed, and indexes again only those whose typing or resolution it changed.
 * Off until an editor queries the session (`enable`): a session no editor reads makes and keeps none.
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

	/** How many times a module's text was lexed here: none for a model made again of the text it was lexed from. */
	var lexes = 0;

	/**
	 * How many times a full model indexed its module's typing here, leaving each of its bodies for a query to index again: none for
	 * one kept across input revisions.
	 */
	var indexings = 0;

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

	/**
	 * How many modules have a model, and how many of those a full one: what the editor's queries keep in the session; and how many
	 * times a module's text was lexed for them, and its typing indexed into a full one.
	 */
	public function counts():{
		models:Int,
		full:Int,
		lexes:Int,
		indexings:Int
	} {
		var models = 0, full = 0;
		for (entry in entries) {
			models++;
			if (entry.full)
				full++;
		}
		return {
			models: models,
			full: full,
			lexes: lexes,
			indexings: indexings
		};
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
		if (entry.typedAt != queries.inputRevision && !kept(entry, state, workspace)) {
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
		if (!entry.full || entry.typedAt != queries.inputRevision && !kept(entry, state, workspace)) {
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
		var entry = entry(state), typing = entry == null ? null : entry.typing;
		return typing == null ? null : typing.bodies.get(name);
	}

	/**
	 * Whether `entry`, indexed from a typing at another input revision, is what indexing `state`'s typing at this one would make,
	 * and is kept as of it: of the module's current text and revision (the entry is of its current tree, `entry`), from the same
	 * typing, and with each name it read resolving in `workspace` as it did. Indexing reads nothing else: its tokens are of the
	 * entry's text, and the types it reads are of its typed functions and fields, which name declarations rather than hold them.
	 */
	function kept(entry:EditorModel, state:ModuleState, workspace:SemanticWorkspace):Bool {
		var typing = entry.typing, resolutions = entry.model.index.resolutions;
		if (typing == null || resolutions == null || entry.source != state.source
			|| entry.model.revision != state.revision)
			return false;
		if (!typing.same(typingOf(entry.program, state, workspace))
			|| !resolutions.hold(workspace.resolveSymbolId, workspace.resolveTypeSymbolId, workspace.resolveEnumCaseId))
			return false;
		entry.typedAt = queries.inputRevision;
		return true;
	}

	/** The entry of `state` for its current syntax, made as a declarations model when it has none. */
	function entry(state:ModuleState):Null<EditorModel> {
		if (!enabled)
			return null;
		var known = entries.get(state.name), ast = state.ast;
		if (known != null
			&& (ast != null ? known.program == ast : known.parsed && known.source == state.source))
			return known;
		return rebuilt(state, false, null);
	}

	/**
	 * A new entry for `state`: of its syntax tree, or of a parse of its text, as the language server recovers a module's syntax,
	 * where the session kept none (one a query store restored); `full` with its tokens and type references. What the entry it
	 * replaces lexed or parsed of the same text it takes instead of lexing again.
	 */
	function rebuilt(state:ModuleState, full:Bool, workspace:Null<SemanticWorkspace>,
			?token:CancellationToken):Null<EditorModel> {
		var known = entries.get(state.name);
		entries.remove(state.name);
		// What the entry made of the same text is of this one: an edit, an overlay and its restoring each make another `SourceFile`.
		var same = known != null && known.source == state.source ? known : null;
		var lexed = same == null ? null : same.lexed;
		var kept = state.ast, program:AstProgram;
		if (kept != null) {
			program = kept;
		} else {
			var parsedTokens = lexed;
			if (parsedTokens == null)
				parsedTokens = try lex(state.source) catch (_:CompileError) null;
			if (parsedTokens == null)
				return null;
			lexed = parsedTokens;
			program = same != null && same.parsed ? same.program : parse(parsedTokens);
		}
		var tokens = TokenTable.empty;
		if (full) {
			var made = lexed ?? lex(state.source);
			lexed = made;
			tokens = made;
		}
		var entry = new EditorModel(program, kept == null, state.source, lexed,
			new SemanticModel(program, state.source, state.name, state.revision, tokens));
		entry.full = full;
		entries.set(state.name, entry);
		if (full && workspace != null)
			entry.model.index.indexTypeReferences(workspace.resolveTypeSymbolId, token);
		return entry;
	}

	/** The tokens of `source`, lexed as the session lexes it (under its defines). */
	function lex(source:SourceFile):TokenTable {
		lexes++;
		return new Lexer(source, ConditionalCompilation.process(source, defines).text).tokenizeTable();
	}

	/** `tokens` parsed as the language server parses a buffer: recovering from what does not parse. */
	static function parse(tokens:TokenTable):AstProgram {
		return try new Parser(tokens).parseProgram() catch (_:CompileError)
			new Parser(tokens).parseProgramRecovering().program;
	}

	/**
	 * What the session's typing at the current input revision gave `state`, whose syntax tree is `program`: its typed functions,
	 * the signatures inferred for its unannotated functions, and its classes' fields with an initializer.
	 */
	function typingOf(program:AstProgram, state:ModuleState, workspace:SemanticWorkspace):EditorTyping {
		var typing = new EditorTyping();
		// Only a function typed from the module's current text: one typed from other text (a failed typing left the units as they
		// were) has spans into that text.
		for (name => unit in state.units.all) {
			var fn = unit.typed;
			if (fn != null && unit.typedAt == state.revision)
				typing.bodies.set(name, fn);
		}
		if (recoveredAt == queries.inputRevision)
			for (fn in recovered)
				if (fn.span.file.path == state.source.path && fn.span.file.text == state.source.text)
					typing.bodies.set(fn.name, fn);
		for (name => fn in typing.bodies)
			if (fn.releasedReaches != null)
				typing.released.set(name, true);
		var record = state.sessionRecord;
		if (record != null)
			for (key => signature in record.inferredSignatures)
				typing.inferred.set(key, signature);
		var typed:Null<TypedProgram> = workspace.typedProgram();
		if (typed != null) {
			var owned:Map<String, Bool> = [];
			for (declaration in program.classes)
				owned.set(ModuleCanonicalizer.typePath(state.name, program.packageName, declaration.name,
					declaration.visibility), true);
			for (declaration in typed.classes)
				if (owned.exists(declaration.name))
					for (field in declaration.fields)
						if (field.initializer != null)
							typing.initializers.push({owner: declaration.name, field: field});
		}
		return typing;
	}

	/**
	 * Indexes what the session's typing at the current input revision gave `state` (`typingOf`): each typed function's signature (a
	 * full model leaves its body for a query to index), the signatures inferred for unannotated functions, and each field's
	 * initializer.
	 */
	function indexTyped(entry:EditorModel, state:ModuleState, workspace:SemanticWorkspace):Void {
		var index = entry.model.index, typing = typingOf(entry.program, state, workspace);
		if (entry.full)
			indexings++;
		entry.unindexed.clear();
		entry.typing = typing;
		for (name => fn in typing.bodies) {
			index.indexTypedSignature(fn, workspace.resolveSymbolId);
			if (entry.full && !typing.released.exists(name))
				entry.unindexed.set(name, true);
		}
		for (key => signature in typing.inferred)
			index.recordInferredSignature(key, signature);
		for (read in typing.initializers) {
			var initializer = read.field.initializer;
			if (initializer != null)
				index.indexTypedInitializer(read.owner + "." + read.field.name, read.field.type, initializer,
					workspace.resolveSymbolId, workspace.resolveEnumCaseId);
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
