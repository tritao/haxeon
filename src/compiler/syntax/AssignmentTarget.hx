package compiler.syntax;

import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.syntax.Ast.TemporaryNumbers;
import compiler.syntax.AstBody.AstBodyBuilder;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstBody.AstStmtId;

typedef StabilizedAssignmentTarget = {
	final target:AstExpression;
	final bindings:Array<AstStatement>;
}

/** Normalizes writable expressions while preserving source evaluation order. */
@:nullSafety(Strict)
class AssignmentTarget {
	public static function stabilize(target:AstExpression, span:compiler.core.Source.SourceSpan,
			spanOf:AstExpression->compiler.core.Source.SourceSpan,
			temporaries:TemporaryNumbers):StabilizedAssignmentTarget {
		var bindings:Array<AstStatement> = [];
		var stable = switch target {
			case Index(array, offset, targetSpan):
				var receiver = temporary(temporaries, "receiver", span), index = temporary(temporaries, "index", span);
				bindings.push(TemporaryDeclaration(receiver, null, array, spanOf(array)));
				bindings.push(TemporaryDeclaration(index, null, offset, spanOf(offset)));
				Index(TemporaryVariable(receiver, spanOf(array)), TemporaryVariable(index, spanOf(offset)), targetSpan);
			case Member(object, field, targetSpan):
				var receiver = temporary(temporaries, "receiver", span);
				// Keep a value receiver as a place, rather than binding an ordinary value copy.
				// The typer checks its original expression before the generated local hides it.
				bindings.push(TemporaryDeclaration(receiver, null, Call("$value.place", [object], spanOf(object)),
					spanOf(object)));
				Member(TemporaryVariable(receiver, spanOf(object)), field, targetSpan);
			case Variable(_, _): target;
			default: target;
		};
		return {target: stable, bindings: bindings};
	}

	public static function stabilizeColumnar(b:AstBodyBuilder, target:AstExprId,
			span:compiler.core.Source.SourceSpan, temporaries:TemporaryNumbers,
			bindings:Array<AstStmtId>):AstExprId {
		return switch b.exprKindAt(target) {
			case KIndex:
				var arrId:AstExprId = b.exprArg0At(target);
				var offId:AstExprId = b.exprArg1At(target);
				var arrSpan = b.exprSpanAt(arrId), offSpan = b.exprSpanAt(offId), targetSpan = b.exprSpanAt(target);
				var receiver = temporary(temporaries, "receiver", span),
					index = temporary(temporaries, "index", span);
				bindings.push(b.emitTemporaryDecl(receiver, null, arrId, arrSpan));
				bindings.push(b.emitTemporaryDecl(index, null, offId, offSpan));
				b.emitIndex(b.emitTemporaryVar(receiver, arrSpan), b.emitTemporaryVar(index, offSpan), targetSpan);
			case KMember:
				var objId:AstExprId = b.exprArg0At(target);
				var field = b.stringAt(b.exprArg1At(target));
				var objSpan = b.exprSpanAt(objId), targetSpan = b.exprSpanAt(target);
				var receiver = temporary(temporaries, "receiver", span);
				var argStart = b.reservePool(1);
				b.setPool(argStart, objId);
				bindings.push(b.emitTemporaryDecl(receiver, null, b.emitCall("$value.place", argStart, 1, objSpan),
					objSpan));
				b.emitMember(b.emitTemporaryVar(receiver, objSpan), field, targetSpan);
			default: target;
		};
	}

	static function temporary(temporaries:TemporaryNumbers, kind:String,
			span:compiler.core.Source.SourceSpan):TemporaryLocal
		return temporaries.make('$' + 'compound:$kind:${span.start}');
}
