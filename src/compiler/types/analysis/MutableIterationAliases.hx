package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstFunction;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstStmtId;
import compiler.syntax.AstBody.AstStmtKind;

/** A concrete iterable representation must not narrow mutable parameters or inferred local storage. */
@:nullSafety(Strict)
class MutableIterationAliases extends BindingWalker {
	final reads:Array<Map<Int, Bool>> = [];
	final dependencies:Map<Int, Map<Int, Bool>> = [];

	/** The parameters and locals of `fn` a concrete representation must not narrow; `resolution` is its body's. */
	public static function ofFunction(fn:AstFunction, resolution:BodyResolution):Map<Int, Bool> {
		var walker = new MutableIterationAliases();
		walker.walkFunctionBody(fn.arguments, fn.body);
		var mutable = resolution.writes();
		// An inferred local can store the parameter inside an object/array, return it
		// from a closure, or pass that storage to another function. Keep the declared
		// protocol at these boundaries; only direct uses specialize concretely.
		for (sources in walker.dependencies)
			for (source in sources.keys())
				mutable.set(source, true);
		return mutable;
	}

	override function statement(statement:AstStatement):Void {
		switch statement {
			case VarDeclaration(_, null, _, _, nameSpan):
				var sources:Map<Int, Bool> = [];
				reads.push(sources);
				super.statement(statement);
				reads.pop();
				dependencies.set(nameSpan.start, sources);
			default:
				super.statement(statement);
		}
	}

	override function columnarStatement(body:AstBody, id:AstStmtId):Void {
		if (body.stmtKindAt(id) == SVarDeclaration && body.stmtArg2At(id) >= 0) {
			var nameSpan = body.extraSpanAt(body.stmtArg2At(id));
			var sources:Map<Int, Bool> = [];
			reads.push(sources);
			super.columnarStatement(body, id);
			reads.pop();
			dependencies.set(nameSpan.start, sources);
		} else {
			super.columnarStatement(body, id);
		}
	}

	override function used(name:String, declaration:Int, span:SourceSpan):Void {
		if (declaration != BindingWalker.NONE)
			for (sources in reads)
				sources.set(declaration, true);
	}
}
