package compiler.types.typing;

import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;

/**
 * The value of an assignment used as one (`AssignmentValue`: `(a = b)`, `(a += b)`, `++a`), as Haxe gives it: the result of the
 * setter where a property's setter stores it, else the value stored. The store's typing hands the value it stores, already
 * converted to the target's type, to `bindId`, which binds it to a local the store then writes; a store through a setter hands
 * the setter's call to `setterId`.
 */
@:nullSafety(Strict)
class AssignedValue {
	final session:TypingSession;
	final span:SourceSpan;
	var bindingId:TypedStmtId = TypedStmtId.NONE;
	var storedId:TypedExprId = TypedExprId.NONE;
	var setterCallId:TypedExprId = TypedExprId.NONE;

	public function new(session:TypingSession, span:SourceSpan) {
		this.session = session;
		this.span = span;
	}

	/**
	 * Binds `valueId`, the value the assignment stores, to a local, and returns the local's read for the store to write. `source`
	 * is the type of what was assigned before it was converted to the target's: the value is known not to be null where that is not
	 * nullable, as a read of the target after the store would be (`StatementTyper`'s flow refinement).
	 */
	public function bindId(builder:TypedBodyBuilder, valueId:TypedExprId, source:CompilerType):TypedExprId {
		if (bindingId != TypedStmtId.NONE)
			throw new InternalError("An assignment stores one value");
		var id = new TypedLocal('$' + 'assigned-value:${session.currentContext.assignedValueTemporary++}');
		var valueType = builder.exprTypeAt(valueId);
		var valueSpan = builder.exprSpanAt(valueId);
		var boundId = ValueCopy.bindId(session, builder, valueId, valueType);
		bindingId = builder.emitVarId(id, boundId, valueSpan);
		var localId = builder.emitLocal(id, valueType, valueSpan),
			known = switch [source, valueType] {
				case [TNull | TNullable(_) | TDynamic, _]: valueType;
				case [_, TNullable(element)]: element;
				default: valueType;
			};
		storedId = TypeRelations.equals(known, valueType) ? localId : builder.emitCastId(localId, known, valueSpan);
		return builder.emitLocal(id, valueType, valueSpan);
	}

	/** `callId`, the call of the setter that stores the value, is the assignment's value. */
	public function setterId(builder:TypedBodyBuilder, callId:TypedExprId):TypedExprId {
		setterCallId = callId;
		return callId;
	}

	/** The assignment as a value, from `statementId`, the store its typing gave. */
	public function valueId(builder:TypedBodyBuilder, statementId:TypedStmtId):TypedExprId {
		var mark = builder.markStmts();
		if (bindingId != TypedStmtId.NONE)
			builder.pushStmt(bindingId);
		if (setterCallId != TypedExprId.NONE)
			return builder.emitBlockSince(mark, setterCallId, builder.exprTypeAt(setterCallId), span);
		if (storedId == TypedExprId.NONE)
			throw new InternalError("An assignment used as a value bound no value");
		builder.pushStmt(statementId);
		return builder.emitBlockSince(mark, storedId, builder.exprTypeAt(storedId), span);
	}
}
