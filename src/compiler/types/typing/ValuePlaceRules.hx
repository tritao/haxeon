package compiler.types.typing;

import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.core.StdlibNames;

/** Writes to values must reach owned storage, rather than a discarded temporary copy. */
class ValuePlaceRules {
	public static function requireWritableId(session:TypingSession, builder:TypedBodyBuilder, receiverId:TypedExprId,
			span:SourceSpan):Void {
		if (!session.relations.isValueClass(builder.exprTypeAt(receiverId)))
			return;
		rejectObservableMutationId(session, builder, receiverId, span);
		checkPlaceId(session, builder, receiverId, span);
	}

	public static function rejectObservableMutationId(session:TypingSession, builder:TypedBodyBuilder,
			receiverId:TypedExprId,
			span:SourceSpan):Void {
		switch builder.exprKindAt(receiverId) {
			case KField:
				var parentId = builder.exprArg0At(receiverId);
				var parentType = builder.exprTypeAt(parentId);
				var name = builder.stringAt(builder.exprArg1At(receiverId));
				if (session.relations.isValueClass(parentType) || session.relations.isNullableValueClass(parentType))
					rejectObservableMutationId(session, builder, parentId, span);
				else if (isObservableField(session, parentType, name))
					throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_PLACE,
						'Cannot mutate a struct inside Observable field "$name"; copy the value, mutate it, and assign it back',
						span));
			case KCast | KAbiCast | KParameterConversion:
				var valueId = builder.exprArg0At(receiverId);
				var valueType = builder.exprTypeAt(valueId);
				if (session.relations.isValueClass(valueType) || session.relations.isNullableValueClass(valueType))
					rejectObservableMutationId(session, builder, valueId, span);
			case KParameterOperation:
				var op = builder.exprParamOpAt(receiverId);
				if (op != null && op.match(Represented(_)) && builder.exprAuxAt(receiverId) == 1)
					rejectObservableMutationId(session, builder, builder.poolAt(builder.exprArg1At(receiverId)), span);
			default:
		}
	}

	static function checkPlaceId(session:TypingSession, builder:TypedBodyBuilder, receiverId:TypedExprId,
			span:SourceSpan):Void {
		switch builder.exprKindAt(receiverId) {
			case KLocal | KCaptured | KIndex:
			case KStaticField:
				FinalFieldRules.rejectStaticMutation(session, builder.stringAt(builder.exprArg0At(receiverId)),
					builder.stringAt(builder.exprArg1At(receiverId)), span);
			case KField:
				var parentId = builder.exprArg0At(receiverId);
				var name = builder.stringAt(builder.exprArg1At(receiverId));
				FinalFieldRules.rejectInstanceMutationId(session, builder, parentId, name, span);
				requireWritableId(session, builder, parentId, span);
			case KParameterOperation:
				var op = builder.exprParamOpAt(receiverId);
				if (op != null && op.match(RawPointer("ref"))) {}
				else if (op != null && op.match(Represented(_)) && builder.exprAuxAt(receiverId) == 1)
					checkPlaceId(session, builder, builder.poolAt(builder.exprArg1At(receiverId)), span);
				else
					rejectTemporarySpan(builder.exprSpanAt(receiverId), span);
			case KCast | KAbiCast | KParameterConversion:
				var valueId = builder.exprArg0At(receiverId);
				var valueType = builder.exprTypeAt(valueId);
				if (session.relations.isValueClass(valueType) || session.relations.isNullableValueClass(valueType))
					checkPlaceId(session, builder, valueId, span);
				else
					rejectTemporarySpan(builder.exprSpanAt(receiverId), span);
			case KCall if (builder.stringAt(builder.exprArg0At(receiverId)) == "$rawptr.ref.flat"):
			default:
				rejectTemporarySpan(builder.exprSpanAt(receiverId), span);
		}
	}

	static function rejectTemporarySpan(origin:SourceSpan, span:SourceSpan):Void {
		var expression = origin.file.slice(origin.start, origin.end);
		throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_PLACE,
			'Cannot mutate temporary struct copy produced by "$expression"; bind it to a local first', span));
	}

	/** Match the same stored, non-@:unobservable fields that receive reactive instrumentation. */
	public static function isObservableField(session:TypingSession, type:CompilerType, name:String):Bool {
		if (!DeclaredConformance.has(session, type, StdlibNames.OBSERVABLE)) return false;
		function find(current:CompilerType):Bool {
			return switch current {
				case TNullable(element): find(element);
				case TInstance(NominalKind.Class, className, _):
					var declaration = session.classForField(className, name);
					if (declaration == null) false;
					else {
						var found:Null<compiler.syntax.Ast.AstField> = null;
						for (field in declaration.fields)
							if (!field.isStatic && field.name == name) {
								found = field;
								break;
							}
						if (found != null) {
							var ignored = false;
							for (metadata in found.metadata) if (metadata.name == "unobservable") ignored = true;
							!ignored && DiffIntrinsics.hasStoredField(found);
						} else if (declaration.base == null) false;
						else find(session.declarations.resolve(declaration.base, declaration.span,
							session.representation.nominalSubstitutions(current)));
					}
				default: false;
			};
		}
		return find(type);
	}
}
