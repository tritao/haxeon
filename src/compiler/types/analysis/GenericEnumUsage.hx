package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast;
import compiler.types.analysis.BindingWalker.BindingKind;

/**
 * Enum instances created only inside a shared body still need their semantic type arguments: a search of a function's
 * declared types, casts, type checks and generic constructions for a type that `mentions`, which each search overrides,
 * accepts.
 */
class GenericEnumUsage extends BindingWalker {
	var found = false;

	function new()
		super();

	function mentions(type:AstType):Bool
		return false;

	/** Whether a type `fn` declares or writes in its body is one `mentions` accepts. */
	public function uses(fn:AstFunction):Bool {
		found = false;
		walkFunction(fn.arguments, fn.body.statements);
		return found;
	}

	override function declared(name:String, declaration:String, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {
		if (type != null && mentions(type)) found = true;
	}

	override function expression(value:AstExpression):Void {
		if (found) return;
		switch value {
			case Cast(_, target, _) if (target != null): if (mentions(target)) found = true;
			case CheckType(_, type, _), IsType(_, type, _): if (mentions(type)) found = true;
			case GenericCall(_, typeArguments, _): for (type in typeArguments) if (mentions(type)) found = true;
			case NewGeneric(name, arguments, _, _): if (mentions(AppliedType(name, arguments))) found = true;
			case NewArray(element, _, _): if (mentions(element)) found = true;
			case NewMap(key, value, _): if (mentions(key) || mentions(value)) found = true;
			case NativeLayoutQuery(_, type, _, _): if (mentions(type)) found = true;
			default:
		}
		super.expression(value);
	}
}
