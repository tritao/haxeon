package compiler.types.typing.keypaths;

import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.syntax.AstExprList;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.DecisionShape;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.Scope;
import compiler.types.typing.AnonymousTypeRegistry;
import compiler.types.typing.BodyTyping;
import compiler.types.typing.DiffIntrinsics;
import compiler.types.typing.ExpressionTyper;
import compiler.types.typing.MemberAccess;
import compiler.types.typing.TypingSession;
import compiler.types.typing.ValueCopy;
import compiler.types.typing.ValuePlaceRules;

/** Path operations preserve typed field access instead of crossing Dynamic. */
@:nullSafety(Strict)
class KeyPathOperations {
	public static function callId(session:TypingSession, receiverId:TypedExprId, name:String,
			arguments:AstExprList, span:SourceSpan,
			scope:Scope, bodyTyper:BodyTyping):TypedExprId {
		var b = bodyTyper.activeBuilder,
			recvType = b.exprTypeAt(receiverId);
		return switch recvType {
			case TKeyPath(root, value, writable) if (name == "then"):
				if (arguments.length != 1) fail(DiagnosticCode.CALL_FORM, "KeyPath.then expects 1 argument", span);
				var nextId = bodyTyper.typeArgumentId(arguments, 0, scope);
				switch b.exprTypeAt(nextId) {
					case TKeyPath(nextRoot, result, nextWritable):
						if (!TypeRelations.equals(value, nextRoot)) fail(DiagnosticCode.VALUE_CONVERSION,
							"KeyPath.then requires matching intermediate types", span);
						var first = KeyPathTyping.knownId(session, b, receiverId),
							second = KeyPathTyping.knownId(session, b, nextId);
						if (first != null && second != null)
							KeyPathTyping.defineId(session, b, root, result, first.fields.concat(second.fields),
								writable && nextWritable, span, false);
						else {
							if (writable && nextWritable && session.relations.isValueClass(value)
								&& (second == null || second.rootWriteback)
								&& KeyPathTyping.mayProjectTrackedStruct(session, root, first))
								fail(DiagnosticCode.VALUE_PLACE,
									"Cannot mutate a struct inside Observable storage through an unknown composed path; compose a read-only KeyPath instead",
									span);
							KeyPathComposition.createId(session, b, receiverId, nextId, root, value, result,
								writable && nextWritable, span);
						}
					default:
						fail(DiagnosticCode.VALUE_CONVERSION, "KeyPath.then requires a key path", span);
						TypedExprId.NONE;
				}
			case TKeyPath(_, _, _) if (name == "toString"):
				if (arguments.length != 0) fail(DiagnosticCode.CALL_FORM, "KeyPath.toString expects no arguments",
					span);
				new AnonymousTypeRegistry(session).register(recvType);
				b.emitField(receiverId, "$display", TString, span);
			case TKeyPath(root, value, _) if (name == "get"):
				if (arguments.length != 1)
					throw new compiler.core.Diagnostic
						.CompileError(new compiler.core.Diagnostic(DiagnosticCode.CALL_FORM,
						'KeyPath.get expects 1 argument, got ${arguments.length}', span));
				var targetId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 0, scope, root), root,
					"key path root"),
					definition = KeyPathTyping.knownId(session, b, receiverId);
				if (definition != null) {
					// The path's fields were checked where the path was formed, which may be another class.
					MemberAccess.allowed(session, () -> {
						var placeId = targetId;
						for (entry in definition.fields)
							placeId = bodyTyper.typedMemberWithFlowId(placeId, entry.field.name, span, scope);
						placeId;
					});
				} else {
					new AnonymousTypeRegistry(session).register(recvType);
					b.emitClosureCall1(b.emitField(receiverId, "$get", TFunction([root], value, []), span), targetId,
						value, span);
				}
			case TKeyPath(root, value, writable) if (name == "set"):
				if (arguments.length != 2) fail(DiagnosticCode.CALL_FORM,
					'KeyPath.set expects 2 arguments, got ${arguments.length}',
					span);
				var definition = KeyPathTyping.knownId(session, b, receiverId);
				if (!writable || definition != null && !definition.writable) {
					var message = definition != null && definition.writeError != null
						? definition.writeError : "Cannot write through a read-only KeyPath";
					fail(StringTools.startsWith(message, "Cannot mutate a struct inside Observable")
						? DiagnosticCode.VALUE_PLACE : DiagnosticCode.VALUE_CONVERSION, message, span);
				}
				var targetId = bodyTyper.typeArgumentId(arguments, 0, scope, root),
					targetType = b.exprTypeAt(targetId);
				if (!session.relations.isAssignable(targetType, root)) fail(DiagnosticCode.VALUE_CONVERSION,
					"Type mismatch for key path root",
					b.exprSpanAt(targetId));
				// A place must retain its storage: ordinary argument coercion copies structs.
				if (!TypeRelations.equals(targetType, root))
					targetId = session.representation.boundaryCastId(b, targetId, root);
				if (definition != null) {
					targetId = MemberAccess.allowed(session, () -> {
						var placeId = targetId;
						for (index in 0...definition.fields.length - 1)
							placeId = bodyTyper.typedMemberWithFlowId(placeId, definition.fields[index].field.name,
								span, scope);
						placeId;
					});
					ValuePlaceRules.requireWritableId(session, b, targetId, span);
					var last = definition.fields[definition.fields.length - 1],
						assignedId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 1, scope, value), value,
							"key path value"),
						stmtMark = b.markStmts();
					b.pushStmt(b.emitFieldAssignId(targetId, last.field.name,
						session.representation.storedFieldId(b, b.exprTypeAt(targetId), last.field.name, assignedId,
							span),
						span));
					b.emitBlockSince(stmtMark, b.emitVoidLiteral(TVoid, span), TVoid, span);
				} else {
					ValuePlaceRules.requireWritableId(session, b, targetId, span);
					var assignedId = bodyTyper.coerceId(bodyTyper.typeArgumentId(arguments, 1, scope, value), value,
						"key path value");
					new AnonymousTypeRegistry(session).register(recvType);
					// A root of a type parameter is written back where what it stands for is a struct.
					session.namesParameter(root)
						? b.encodeExpr(session.represent([root, value],
							[b.decodeExpr(receiverId), b.decodeExpr(targetId), b.decodeExpr(assignedId)],
							SetsPath, TVoid, span,
							(types, made) -> writeThroughTree(session, made[0], made[1], made[2], types[0], types[1],
								span)))
						: writeThroughId(session, b, receiverId, targetId, assignedId, root, value, span);
				}
			default: TypedExprId.NONE;
		};
	}

	static function writeThroughTree(session:TypingSession, receiver:TypedExpression, target:TypedExpression,
			assigned:TypedExpression, root:CompilerType, value:CompilerType, span:SourceSpan):TypedExpression {
		var tb = new TypedBodyBuilder();
		tb.begin();
		var id = writeThroughId(session, tb, tb.encodeExpr(receiver), tb.encodeExpr(target), tb.encodeExpr(assigned),
			root, value, span);
		return tb.decodeExpr(id);
	}

	/**
	 * `targetId`, a place of type `root`, set to `assignedId`, of type `value`, through the path `receiverId`, whose fields are not
	 * known here: a struct root is written back once the path's setter returns it changed.
	 */
	static function writeThroughId(session:TypingSession, b:TypedBodyBuilder, receiverId:TypedExprId,
			targetId:TypedExprId, assignedId:TypedExprId, root:CompilerType, value:CompilerType,
			span:SourceSpan):TypedExprId {
		var valueRoot = session.relations.isValueClass(session.represented(root)),
			stmtMark = b.markStmts(),
			pathId = holdId(session, b, receiverId, "path", span),
			placeId = valueRoot ? capturePlaceId(session, b, targetId, span) : holdId(session, b, targetId, "root",
				span),
			heldId = holdId(session, b, assignedId, "value", span),
			rootValueId = valueRoot ? holdId(session, b, ValueCopy.bindId(session, b, placeId, root), "root",
				span) : placeId;
		var setterId = b.emitField(pathId, "$set", TFunction([root, value], root, []), span),
			updatedId = b.emitClosureCall2(setterId, rootValueId, heldId, root, span);
		if (valueRoot) {
			var resultId = holdId(session, b, updatedId, "updated", span),
				writesRootId = b.emitField(pathId, "$writeback", TBool, span),
				thenMark = b.markStmts();
			storePlaceId(session, b, placeId, resultId, span);
			var thenCount = b.stmtStack.length - thenMark;
			b.pushStmt(b.emitIfId(writesRootId, b.commitStmts(thenMark), thenCount, 0, 0, span));
		} else
			b.pushStmt(b.emitExpressionStmtId(updatedId, span));
		return b.emitBlockSince(stmtMark, b.emitVoidLiteral(TVoid, span), TVoid, span);
	}

	public static function holdId(session:TypingSession, b:TypedBodyBuilder, valueId:TypedExprId, purpose:String,
			span:SourceSpan):TypedExprId {
		var name = new TypedLocal(session.temporaryName("$keypath:" + purpose + ":"));
		b.pushStmt(b.emitVarId(name, valueId, span));
		return b.emitLocal(name, b.exprTypeAt(valueId), span);
	}

	/** Capture reference receivers and indices once, without copying an enclosing struct place. */
	static function capturePlaceId(session:TypingSession, b:TypedBodyBuilder, placeId:TypedExprId,
			span:SourceSpan):TypedExprId
		return switch b.exprKindAt(placeId) {
			case KCall if (b.stringAt(b.exprArg0At(placeId)) == "$rawptr.ref.flat" && b.exprAuxAt(placeId) == 1):
				var pointerId = b.poolAt(b.exprArg1At(placeId));
				b.emitCall1("$rawptr.ref.flat", holdId(session, b, pointerId, "pointer", span), b.exprTypeAt(placeId),
					b.exprSpanAt(placeId));
			case KField:
				var parentId = b.exprArg0At(placeId),
					name = b.stringAt(b.exprArg1At(placeId)),
					parentType = b.exprTypeAt(parentId),
					receiverId = session.relations.isValueClass(parentType)
						|| session.relations.isNullableValueClass(parentType)
						? capturePlaceId(session, b, parentId, span) : holdId(session, b, parentId, "owner", span);
				b.emitField(receiverId, name, b.exprTypeAt(placeId), b.exprSpanAt(placeId));
			case KIndex:
				var receiverId = holdId(session, b, b.exprArg0At(placeId), "array", span),
					offsetId = holdId(session, b, b.exprArg1At(placeId), "index", span);
				b.emitIndexIds(receiverId, offsetId, b.exprTypeAt(placeId), b.exprSpanAt(placeId));
			case KCast:
				b.emitCastId(capturePlaceId(session, b, b.exprArg0At(placeId), span), b.exprTypeAt(placeId),
					b.exprSpanAt(placeId), b.exprArg1At(placeId) != 0);
			case KAbiCast:
				b.emitAbiCastId(capturePlaceId(session, b, b.exprArg0At(placeId), span), b.exprTypeAt(placeId),
					b.exprSpanAt(placeId));
			default: placeId;
		};

	static function storePlaceId(session:TypingSession, b:TypedBodyBuilder, placeId:TypedExprId, valueId:TypedExprId,
			span:SourceSpan):Void {
		var scope = session.currentContext.scope;
		switch b.exprKindAt(placeId) {
			case KCall if (b.stringAt(b.exprArg0At(placeId)) == "$rawptr.ref.flat" && b.exprAuxAt(placeId) == 1):
				copyFieldsId(session, b, placeId, valueId, span);
			// A value local in a cell is replaced whole, as the closures that share the cell see it.
			case KLocal:
				var local = b.localAt(b.exprArg0At(placeId));
				if (session.relations.isValueClass(session.represented(b.exprTypeAt(placeId)))
					&& session.currentContext.storage.cell(local) == null)
					copyFieldsId(session, b, placeId, valueId, span);
				else
					b.pushStmt(b.emitAssignId(local, valueId, span));
			case KCaptured:
				var name = b.stringAt(b.exprArg0At(placeId));
				if (scope != null && ExpressionTyper.isCellCapture(scope, name))
					b.pushStmt(b.emitCapturedAssignId(name, valueId, span));
				else
					throw new InternalError("Unsupported key path root place");
			case KField:
				b.pushStmt(b.emitFieldAssignId(b.exprArg0At(placeId), b.stringAt(b.exprArg1At(placeId)), valueId,
					span));
			case KStaticField:
				if (session.relations.isValueClass(session.represented(b.exprTypeAt(placeId))))
					// Static value storage already owns its box. Copy lanes back into it instead
					// of allocating a new object for the accessor's scalar result on every write.
					copyFieldsId(session, b, placeId, valueId, span);
				else
					b.pushStmt(b.emitStaticFieldAssignId(b.stringAt(b.exprArg0At(placeId)),
						b.stringAt(b.exprArg1At(placeId)), valueId, span));
			case KIndex:
				b.pushStmt(b.emitIndexAssignId(b.exprArg0At(placeId), b.exprArg1At(placeId), valueId, span));
			case KCast | KAbiCast:
				var innerId = b.exprArg0At(placeId),
					innerType = b.exprTypeAt(innerId),
					assignedId = switch innerType {
						case TNullable(_): b.emitNullableWrapId(valueId, innerType, span);
						default: b.emitCastId(valueId, innerType, span);
					};
				storePlaceId(session, b, innerId, assignedId, span);
			default: throw new InternalError("Unsupported key path root place");
		}
	}

	static function copyFieldsId(session:TypingSession, b:TypedBodyBuilder, placeId:TypedExprId, valueId:TypedExprId,
			span:SourceSpan):Void {
		// A place of a type parameter has the fields of the struct the body's representation makes it.
		var type = session.represented(b.exprTypeAt(placeId));
		for (entry in DiffIntrinsics.conformanceFields(session, type)) {
			var physical = session.representation.resolveField(type, entry.field.name, span).physical;
			var sourceId = b.emitField(valueId, entry.field.name, physical, span);
			if (session.relations.isValueClass(entry.type)) {
				var destinationId = b.emitField(placeId, entry.field.name, physical, span);
				copyFieldsId(session, b, destinationId, sourceId, span);
			} else
				b.pushStmt(b.emitFieldAssignId(placeId, entry.field.name, sourceId, span));
		}
	}

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new compiler.core.Diagnostic.CompileError(new compiler.core.Diagnostic(code, message, span));
}
