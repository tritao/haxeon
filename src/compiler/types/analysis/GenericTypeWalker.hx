package compiler.types.analysis;

import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.types.analysis.BindingWalker.BindingKind;

/**
 * One definition of the type occurrences that can affect a generic representation. An enum
 * search stops on a match. Contract printing visits every occurrence while checking aliases.
 * An alias-only walk can skip decoding types from columnar expressions.
 */
class GenericTypeWalker extends BindingWalker {
	final inspectTypes:Bool;
	var found = false;

	function new(inspectTypes:Bool) {
		super();
		this.inspectTypes = inspectTypes;
	}

	function mentions(type:AstType):Bool
		return false;

	/** Whether a type `fn` declares or writes in its body is one `mentions` accepts. */
	function scanTypes(fn:AstFunction):Bool {
		found = false;
		walkFunctionBody(fn.arguments, fn.body);
		return found;
	}

	override function declared(name:String, declaration:Int, kind:BindingKind, type:Null<AstType>,
			initializer:Null<AstExpression>, nameSpan:Null<SourceSpan>):Void {
		if (inspectTypes && type != null && mentions(type)) found = true;
	}

	override function expression(value:AstExpression):Void {
		if (found) return;
		if (!inspectTypes) {
			super.expression(value);
			return;
		}
		switch value {
			case Cast(_, target, _) if (target != null): if (mentions(target)) found = true;
			case CheckType(_, type, _), IsType(_, type, _), SafeCast(_, type, _): if (mentions(type)) found = true;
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
		if (!inspectTypes) {
			super.columnarExpression(body, id);
			return;
		}
		switch body.exprKindAt(id) {
			case KCast:
				var typeId = body.exprArg1At(id);
				if (typeId >= 0 && mentions(body.typeAt(typeId))) found = true;
			case KCheckType | KIsType | KSafeCast | KNativeLayoutQuery:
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
