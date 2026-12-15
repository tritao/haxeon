package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;

/** A concrete iterable representation must not narrow mutable parameters or inferred local storage. */
@:nullSafety(Strict)
class MutableIterationAliases extends GenericTypeWalker {
	final types:Null<Array<AstType>>;
	// Only the union of sources matters, including reads nested inside closures or other initializers.
	final aliases:Map<Int, Bool> = [];
	var initializerDepth = 0;
	var mayWrite = false;

	public var assignments(default, null):Map<Int, Bool> = [];

	/** When supplied, append the representation types in encounter order during the same walk. */
	public function new(fn:AstFunction, ?resolutions:compiler.types.typing.SyntaxResolutions, ?types:Array<AstType>) {
		super(types != null);
		this.types = types;
		scanTypes(fn);
		// Local inline functions may require another resolution pass. Otherwise bodies with no
		// writes can skip building a reference table when printing their call contract.
		if (mayWrite)
			assignments = (resolutions == null ? BodyResolution.ofBody(fn.arguments,
				fn.body) : resolutions.ofFunction(fn)).writes();
	}

	override function mentions(type:AstType):Bool {
		if (types != null)
			types.push(type);
		return false;
	}

	public inline function contains(declaration:Int):Bool
		return aliases.exists(declaration) || assignments.exists(declaration);

	override function written(name:String, declaration:Int, span:SourceSpan):Void
		mayWrite = true;

	override function closureInline(declaration:Int):Void
		mayWrite = true;

	override function statement(statement:AstStatement):Void {
		switch statement {
			case VarDeclaration(_, null, _, _, _):
				initializerDepth++;
				super.statement(statement);
				initializerDepth--;
			default:
				super.statement(statement);
		}
	}

	override function columnarStatement(body:AstBody, id:AstStmtId):Void {
		var inferred = body.stmtKindAt(id) == SVarDeclaration && body.stmtArg2At(id) >= 0;
		if (inferred)
			initializerDepth++;
		super.columnarStatement(body, id);
		if (inferred)
			initializerDepth--;
	}

	override function used(name:String, declaration:Int, span:SourceSpan):Void {
		if (initializerDepth > 0 && declaration != BindingWalker.NONE)
			aliases.set(declaration, true);
	}
}
