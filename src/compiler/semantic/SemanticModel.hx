package compiler.semantic;

import compiler.core.Source.SourceFile;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Lexer;
import compiler.syntax.TokenTable;
import compiler.types.DeclarationIndex;

/** Immutable, revision-bound semantic facts derived from one parsed module. */
class SemanticModel {
	public final revision:Int;
	public final program:AstProgram;
	public final declarations:DeclarationIndex;

	/**
	 * The index of the module's declarations, made when first read. A first analysis makes a model of each module it parses
	 * and another of each it then types (`FrontendTypingPhase.rebuildSemanticIndex`), which replaces the first before anything
	 * read it: indexing both was a tenth of an editor's first analysis of a large workspace.
	 */
	public var index(get, never):SemanticIndex;

	/** The module's name (`ModuleState.name`), which starts the ids of its symbols. */
	public final module:String;

	final tokens:TokenTable;
	var built:Null<SemanticIndex> = null;

	public function new(program:AstProgram, source:SourceFile, module:String, revision:Int, ?tokens:TokenTable) {
		this.revision = revision;
		this.program = program;
		this.module = module;
		this.declarations = DeclarationIndex.forModule(program, source);
		this.tokens = tokens == null ? new Lexer(source).tokenizeTable() : tokens;
	}

	// Pure to its readers: it gives the same index at every read, so what they narrowed before it stays so.
	@:pure function get_index():SemanticIndex {
		var index = built;
		if (index == null)
			built = index = new SemanticIndex(module, revision, declarations, tokens);
		return index;
	}
}
