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

/**
 * Normalizes writable expressions while preserving source evaluation order. The temporaries of one target are named
 * `<name>:receiver` and `<name>:index`, `name` numbered within the function (`TemporaryNumbers.name`, `Parser.temporaryName`).
 */
class AssignmentTarget {
	/** With the typer's numbers, which are the function's, so they name the temporaries too. */
	public static function stabilize(target:AstExpression, spanOf:(AstExpression) -> compiler.core.Source.SourceSpan,
			temporaries:TemporaryNumbers):StabilizedAssignmentTarget {
		var bindings:Array<AstStatement> = [];
		var stable = switch target {
			case Index(array, offset, targetSpan):
				var name = temporaries.name('$' + 'compound:'),
					receiver = temporary(temporaries, name, "receiver"),
					index = temporary(temporaries, name, "index");
				bindings.push(TemporaryDeclaration(receiver, null, array, spanOf(array)));
				bindings.push(TemporaryDeclaration(index, null, offset, spanOf(offset)));
				Index(TemporaryVariable(receiver, spanOf(array)), TemporaryVariable(index, spanOf(offset)), targetSpan);
			case Member(object, field, targetSpan, nameSpan):
				var receiver = temporary(temporaries, temporaries.name('$' + 'compound:'), "receiver");
				// Keep a value receiver as a place, rather than binding an ordinary value copy.
				// The typer checks its original expression before the generated local hides it.
				bindings.push(TemporaryDeclaration(receiver, null, Call("$value.place", [object], spanOf(object)),
					spanOf(object)));
				Member(TemporaryVariable(receiver, spanOf(object)), field, targetSpan, nameSpan);
			case Variable(_, _): target;
			default: target;
		};
		return {target: stable, bindings: bindings};
	}

	/** Whether `stabilizeColumnar` binds parts of `target`, so it needs a name. */
	public static function binds(b:AstBodyBuilder, target:AstExprId):Bool
		return switch b.exprKindAt(target) {
			case KIndex | KMember: true;
			default: false;
		};

	/** With the parser's numbers, which are a file's, so the parser names the target's temporaries (`name`). */
	public static function stabilizeColumnar(b:AstBodyBuilder, target:AstExprId, temporaries:TemporaryNumbers,
			name:String, bindings:Array<AstStmtId>):AstExprId {
		return switch b.exprKindAt(target) {
			case KIndex:
				var arrId:AstExprId = b.exprArg0At(target);
				var offId:AstExprId = b.exprArg1At(target);
				var arrSpan = b.exprSpanAt(arrId), offSpan = b.exprSpanAt(offId), targetSpan = b.exprSpanAt(target);
				var receiver = temporary(temporaries, name, "receiver"),
					index = temporary(temporaries, name, "index");
				bindings.push(b.emitTemporaryDecl(receiver, null, arrId, arrSpan));
				bindings.push(b.emitTemporaryDecl(index, null, offId, offSpan));
				b.emitIndex(b.emitTemporaryVar(receiver, arrSpan), b.emitTemporaryVar(index, offSpan), targetSpan);
			case KMember:
				var objId:AstExprId = b.exprArg0At(target);
				var field = b.stringAt(b.exprArg1At(target));
				var objSpan = b.exprSpanAt(objId), targetSpan = b.exprSpanAt(target);
				var receiver = temporary(temporaries, name, "receiver");
				var argStart = b.reservePool(1);
				b.setPool(argStart, objId);
				bindings.push(b.emitTemporaryDecl(receiver, null, b.emitCall("$value.place", argStart, 1, objSpan),
					objSpan));
				var next = b.emitMember(b.emitTemporaryVar(receiver, objSpan), field, targetSpan);
				b.copyExprNameSpanToExpr(target, next);
				next;
			default: target;
		};
	}

	static function temporary(temporaries:TemporaryNumbers, name:String, part:String):TemporaryLocal
		return temporaries.make(name + ':' + part);
}
