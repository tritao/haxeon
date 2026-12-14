package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.types.analysis.BindingWalker.BindingKind;

/**
 * Enum instances created only inside a shared body still need their semantic type arguments: a search of a function's
 * declared types, casts, type checks and generic constructions for a type that `mentions`, which each search overrides,
 * accepts.
 */
@:nullSafety(Strict)
class GenericEnumUsage extends BindingWalker {
	var found = false;

	function new()
		super();

	function mentions(type:AstType):Bool
		return false;

	/** Whether a type `fn` declares or writes in its body is one `mentions` accepts. */
	public function uses(fn:AstFunction):Bool {
		found = false;
		walkFunctionBody(fn.arguments, fn.body);
		return found;
	}

	override function declared(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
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

	override function columnarExpression(body:AstBody, id:AstExprId):Void {
		if (found) return;
		switch body.exprKindAt(id) {
			case KCast:
				var typeId = body.exprArg1At(id);
				if (typeId >= 0 && mentions(body.typeAt(typeId))) found = true;
			case KCheckType | KIsType | KNativeLayoutQuery:
				if (mentions(body.typeAt(body.exprArg1At(id)))) found = true;
			case KGenericCall:
				var start = body.exprArg1At(id), count = body.exprAuxAt(id);
				for (i in 0...count) if (mentions(body.typeAt(body.poolAt(start + i)))) {
					found = true;
					break;
				}
			case KNewGeneric:
				var meta = body.exprArg1At(id);
				if (mentions(AppliedType(body.strings[body.exprArg0At(id)],
					body.decodeTypes(body.poolAt(meta), body.poolAt(meta + 1))))) found = true;
			case KNewArray:
				if (mentions(body.typeAt(body.exprArg0At(id)))) found = true;
			case KNewMap:
				if (mentions(body.typeAt(body.exprArg0At(id))) || mentions(body.typeAt(body.exprArg1At(id))))
					found = true;
			default:
		}
		super.columnarExpression(body, id);
	}
}
