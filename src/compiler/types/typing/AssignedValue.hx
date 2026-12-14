package compiler.types.typing;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;

/**
 * The value of an assignment used as one (`AssignmentValue`: `(a = b)`, `(a += b)`, `++a`), as Haxe gives it: the result of the
 * setter where a property's setter stores it, else the value stored. The store's typing hands the value it stores, already
 * converted to the target's type, to `bind`, which binds it to a local the store then writes; a store through a setter hands
 * the setter's call to `setter`.
 */
@:nullSafety(Strict)
class AssignedValue {
	final session:TypingSession;
	final span:SourceSpan;
	var binding:Null<TypedStatement> = null;
	var stored:Null<TypedExpression> = null;
	var setterCall:Null<TypedExpression> = null;

	public function new(session:TypingSession, span:SourceSpan) {
		this.session = session;
		this.span = span;
	}

	/**
	 * Binds `value`, the value the assignment stores, to a local, and returns the local's read for the store to write. `source` is
	 * the type of what was assigned before it was converted to the target's: the value is known not to be null where that is not
	 * nullable, as a read of the target after the store would be (`StatementTyper`'s flow refinement).
	 */
	public function bind(value:TypedExpression, source:CompilerType):TypedExpression {
		if (binding != null)
			throw new InternalError("An assignment stores one value");
		var id = new TypedLocal('$' + 'assigned-value:${session.currentContext.assignedValueTemporary++}');
		binding = TVar(id, ValueCopy.bind(session, value, value.type), value.span);
		var local = new TypedExpression(TLocal(id), value.type, value.span),
			known = switch [source, value.type] {
				case [TNull | TNullable(_) | TDynamic, _]: value.type;
				case [_, TNullable(element)]: element;
				default: value.type;
			};
		stored = TypeRelations.equals(known, value.type) ? local : new TypedExpression(TCast(local), known, value.span);
		return local;
	}

	/** Columnar version of `bind`. */
	public function bindId(builder:TypedBodyBuilder, valueId:TypedExprId, source:CompilerType):TypedExprId {
		if (binding != null)
			throw new InternalError("An assignment stores one value");
		var id = new TypedLocal('$' + 'assigned-value:${session.currentContext.assignedValueTemporary++}');
		var valueType = builder.exprTypeAt(valueId);
		var valueSpan = builder.exprSpanAt(valueId);
		var boundId = ValueCopy.bindId(session, builder, valueId, valueType);
		binding = TVar(id, builder.decodeExpr(boundId), valueSpan);
		var local = new TypedExpression(TLocal(id), valueType, valueSpan),
			known = switch [source, valueType] {
				case [TNull | TNullable(_) | TDynamic, _]: valueType;
				case [_, TNullable(element)]: element;
				default: valueType;
			};
		stored = TypeRelations.equals(known, valueType) ? local : new TypedExpression(TCast(local), known, valueSpan);
		return builder.emitLocal(id, valueType, valueSpan);
	}

	/** `call`, the call of the setter that stores the value, is the assignment's value. */
	public function setter(call:TypedExpression):TypedExpression {
		setterCall = call;
		return call;
	}

	/** Columnar version of `setter`. */
	public function setterId(builder:TypedBodyBuilder, callId:TypedExprId):TypedExprId {
		setterCall = builder.decodeExpr(callId);
		return callId;
	}

	/** The assignment as a value, from `statement`, the store its typing gave. */
	public function value(statement:TypedStatement):TypedExpression {
		var statements:Array<TypedStatement> = binding == null ? [] : [binding];
		var setterCall = this.setterCall;
		if (setterCall != null)
			return new TypedExpression(TBlockExpression(statements, setterCall), setterCall.type, span);
		var stored = this.stored;
		if (stored == null)
			throw new InternalError("An assignment used as a value bound no value");
		statements.push(statement);
		return new TypedExpression(TBlockExpression(statements, stored), stored.type, span);
	}
}
