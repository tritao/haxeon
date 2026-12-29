package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.semantic.SemanticSignature;
import compiler.syntax.AssignmentTarget;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.Scope;
import compiler.types.analysis.Scope.LocalBinding;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.generators.ValueEqualityGenerator;

/** Unary, binary, bitwise, comparison, equality, postfix increment, and numeric type-parameter operators for `ExpressionTyper`. */
@:allow(compiler.types.typing)
class ExpressionOperatorTyper {
	static function typeColumnarPostfixIncrementId(typer:ExpressionTyper, body:AstBody, id:AstExprId,
			scope:Scope):TypedExprId {
		var targetId:AstExprId = body.exprArg0At(id);
		var delta = body.exprArg1At(id);
		var span = body.exprSpanAt(id);
		var binding = localAtColumnar(typer, body, targetId, scope);
		var fast = finishPostfixLocalId(typer, binding, delta, span, scope);
		if (fast != TypedExprId.NONE)
			return fast;
		return postfixIncrementId(typer, body, targetId, delta, span, scope);
	}

	static function finishPostfixLocalId(typer:ExpressionTyper, binding:Null<LocalBinding>, delta:Int, span:SourceSpan,
			scope:Scope):TypedExprId {
		if (binding != null && !binding.receiver && binding.localFunction == null
			&& (binding.declared.match(TInt) || binding.declared.match(TFloat))
			&& scope.captureBinding(binding.source) == null) {
			scope.invalidateExpressionsForBinding(binding);
			return typer.bodyTyper.activeBuilder.emitPostfixLocalId(binding.local, delta, binding.declared, span);
		}
		return TypedExprId.NONE;
	}

	static function logicalNotTypedId(typer:ExpressionTyper, vId:TypedExprId, span:SourceSpan,
			scope:Scope):TypedExprId {
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator1Id("!", vId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var b = typer.bodyTyper.activeBuilder;
		vId = ConversionResolver.boolValueId(vId, typer.bodyTyper, Operand(span));
		if (!sameType(b.exprTypeAt(vId), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical negation requires Bool", span);
		return b.emitUnary(KNot, vId, TBool, span);
	}

	static function finishFastBinaryId(typer:ExpressionTyper, lId:TypedExprId, rId:TypedExprId, scope:Scope,
			kind:TypedExprKind, span:SourceSpan, expected:Null<CompilerType>):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		if (lt.match(TInt) && rt.match(TInt))
			return b.emitBinary(kind, lId, rId, TInt, span);
		if (kind != KMod && lt.match(TFloat) && rt.match(TFloat))
			return b.emitBinary(kind, lId, rId, TFloat, span);
		if (kind == KAdd && lt.match(TString) && rt.match(TString))
			return b.emitBinary(KAdd, lId, rId, TString, span);
		return switch kind {
			case KAdd: arithmeticTypedId(typer, lId, rId, scope, true, span, expected);
			case KSub: arithmeticTypedId(typer, lId, rId, scope, false, span, expected);
			case KMul: numericTypedId(typer, lId, rId, scope, 2, span, expected);
			case KMod: moduloTypedId(typer, lId, rId, scope, span);
			default: throw new InternalError("Unexpected binary kind");
		};
	}

	static function finishFastDivId(typer:ExpressionTyper, lId:TypedExprId, rId:TypedExprId, scope:Scope,
			span:SourceSpan, expected:Null<CompilerType>):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		if (lt.match(TFloat) && rt.match(TFloat))
			return b.emitBinary(KDiv, lId, rId, TFloat, span);
		if (lt.match(TInt) && rt.match(TInt))
			return b.emitBinary(KDiv, b.emitIntToFloatId(lId, b.exprSpanAt(lId)),
				b.emitIntToFloatId(rId, b.exprSpanAt(rId)), TFloat, span);
		return numericTypedId(typer, lId, rId, scope, 3, span, expected);
	}

	static function finishNotId(typer:ExpressionTyper, vId:TypedExprId, span:SourceSpan, scope:Scope):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		if (b.exprTypeAt(vId).match(TBool))
			return b.emitUnary(KNot, vId, TBool, span);
		return logicalNotTypedId(typer, vId, span, scope);
	}

	static function negateExpectedType(typer:ExpressionTyper, expectedType:Null<CompilerType>):Null<CompilerType>
		return switch expectedType {
			case TInt64, TNativeScalar("f32"): expectedType;
			default: expectedType != null && isSignedTypeParameter(typer, expectedType) ? expectedType : null;
		};

	static function finishNegateId(typer:ExpressionTyper, vId:TypedExprId, span:SourceSpan, scope:Scope):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(vId);
		if (vt.match(TInt) || vt.match(TFloat))
			return b.emitUnary(KNegate, vId, vt, span);
		return negateTypedId(typer, vId, span, scope);
	}

	static function requireBoolOperandId(typer:ExpressionTyper, rawId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var id = ConversionResolver.boolValueId(rawId, typer.bodyTyper, Operand(span));
		if (!sameType(b.exprTypeAt(id), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical operators require Bool operands", span);
		return id;
	}

	/** `left && right` or `left || right`, the right operand typed in `rightScope`, which `scope` then joins. */
	static function logicalJoinId(typer:ExpressionTyper, lId:TypedExprId, rId:TypedExprId, scope:Scope,
			rightScope:Scope, isAnd:Bool, span:SourceSpan):TypedExprId {
		// Control continues either without the right operand (the scope after the left) or after it.
		scope.join([scope, rightScope]);
		return typer.bodyTyper.activeBuilder.emitBinary(isAnd ? KAnd : KOr, lId, rId, TBool, span);
	}

	static function finishFastBitwiseId(typer:ExpressionTyper, lId:TypedExprId, rId:TypedExprId, scope:Scope,
			operation:Int, kind:TypedExprKind, span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		if (b.exprTypeAt(lId).match(TInt) && b.exprTypeAt(rId).match(TInt))
			return b.emitBinary(kind, lId, rId, TInt, span);
		return bitwiseTypedId(typer, lId, rId, scope, operation, span);
	}

	static function finishFastOrderId(typer:ExpressionTyper, lId:TypedExprId, rId:TypedExprId, scope:Scope,
			operation:Int, kind:TypedExprKind, reversed:Bool, span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		if ((lt.match(TInt) && rt.match(TInt)) || (lt.match(TFloat) && rt.match(TFloat)))
			return reversed ? b.emitBinary(kind, rId, lId, TBool, span) : b.emitBinary(kind, lId, rId, TBool, span);
		return comparisonTypedId(typer, lId, rId, scope, operation, span,
			reversed ? (operation == 0 ? ">" : ">=") : null,
			reversed);
	}

	static function finishFastEqualityId(typer:ExpressionTyper, lId:TypedExprId, rId:TypedExprId, scope:Scope,
			negated:Bool, span:SourceSpan):TypedExprId {
		var session = typer.session, b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		var simple = (lt.match(TInt) && rt.match(TInt)) || (lt.match(TFloat) && rt.match(TFloat))
			|| (lt.match(TBool) && rt.match(TBool)) || (lt.match(TString) && rt.match(TString));
		if (!simple && sameType(lt, rt))
			switch lt {
				case TInstance(NominalKind.Class, name, []):
					var decl = session.classDecls.headerById(name.symbol);
					simple = decl == null || decl.isStruct != true;
				case TInstance(NominalKind.Enum, name, []):
					var decl = session.enumDecls.getById(name.symbol);
					if (decl != null) {
						var hasPayload = false;
						for (c in decl.cases)
							if (c.params.length > 0) {
								hasPayload = true;
								break;
							}
						simple = !hasPayload;
					}
				// An interface extending `Equatable` compares its values by their dynamic type's equality (`equalAs`), not by identity.
				case TInstance(NominalKind.Interface, _, []):
					simple = !DeclaredConformance.isEquatableInterface(session, lt);
				case TArray(_) | TDynamic:
					simple = true;
				default:
			}
		if (simple) {
			var eqId = b.emitBinary(KEqual, lId, rId, TBool, span);
			return negated ? b.emitUnary(KNot, eqId, TBool, span) : eqId;
		}
		if (lt.match(TNullable(_)) && rt.match(TNull) && b.exprKindAt(rId) == KNullLiteral) {
			var wrapped = b.emitNullableWrapId(rId, lt, b.exprSpanAt(rId));
			var eqId = b.emitBinary(KEqual, lId, wrapped, TBool, span);
			return negated ? b.emitUnary(KNot, eqId, TBool, span) : eqId;
		}
		if (lt.match(TNull) && rt.match(TNullable(_)) && b.exprKindAt(lId) == KNullLiteral) {
			var wrapped = b.emitNullableWrapId(lId, rt, b.exprSpanAt(lId));
			var eqId = b.emitBinary(KEqual, wrapped, rId, TBool, span);
			return negated ? b.emitUnary(KNot, eqId, TBool, span) : eqId;
		}
		return negated ? notEqualTypedId(typer, lId, rId, scope, span) : comparisonTypedId(typer, lId, rId, scope, 2,
			span, "==", false);
	}

	static function dynamicOperation1Id(typer:ExpressionTyper, name:String, operandId:TypedExprId, result:CompilerType,
			span:SourceSpan):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		if (!sameType(b.exprTypeAt(operandId), TDynamic))
			return TypedExprId.NONE;
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OPS);
		var boxed = bodyTyper.coerceId(operandId, TDynamic, "dynamic operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		var mark = b.markExprs();
		b.pushExpr(boxed);
		var argsStart = b.commitExprs(mark);
		return b.emitCallIds(StdlibNames.DYNAMIC_OPS + "." + name, argsStart, 1, result, span);
	}

	static function dynamicOperation2Id(typer:ExpressionTyper, name:String, leftId:TypedExprId, rightId:TypedExprId,
			result:CompilerType, span:SourceSpan, orderable:Bool = false):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftDyn = sameType(lt, TDynamic), rightDyn = sameType(rt, TDynamic);
		if (!leftDyn && !rightDyn)
			return TypedExprId.NONE;
		if (!leftDyn && !isNumeric(typer, lt) && !(orderable && sameType(lt, TString)))
			return TypedExprId.NONE;
		if (!rightDyn && !isNumeric(typer, rt) && !(orderable && sameType(rt, TString)))
			return TypedExprId.NONE;
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OPS);
		var boxedLeft = bodyTyper.coerceId(leftId, TDynamic, "dynamic operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		var boxedRight = bodyTyper.coerceId(rightId, TDynamic, "dynamic operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		var mark = b.markExprs();
		b.pushExpr(boxedLeft);
		b.pushExpr(boxedRight);
		var argsStart = b.commitExprs(mark);
		return b.emitCallIds(StdlibNames.DYNAMIC_OPS + "." + name, argsStart, 2, result, span);
	}

	static function negateTypedId(typer:ExpressionTyper, vId:TypedExprId, span:SourceSpan, scope:Scope):TypedExprId {
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator1Id("u-", vId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var dimensional = DimensionalOps.typeNegateId(typer.session, typer.bodyTyper, vId, span);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		var b = typer.bodyTyper.activeBuilder;
		vId = ConversionResolver.plainValueId(vId, typer.bodyTyper, UnaryOperand(span));
		var dynamicResult = dynamicOperation1Id(typer, "neg", vId, TFloat, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var vt = b.exprTypeAt(vId);
		if (isSignedTypeParameter(typer, vt)) {
			var mark = b.markExprs();
			b.pushExpr(vId);
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericUnary(0), argsStart, 1, vt, span);
		}
		if (!isNumeric(typer, vt))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				"Numeric negation requires an Int, Int64, Float or Float32 operand", span);
		return b.emitUnary(KNegate, vId, vt, span);
	}

	static function localAtColumnar(typer:ExpressionTyper, body:AstBody, id:AstExprId, scope:Scope):Null<LocalBinding>
		return switch body.exprKindAt(id) {
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				typer.bodyTyper.referenceBinding(name, body.exprSpanAt(id), name, scope);
			case KDeclaredVariable:
				scope.bindingOf(body.exprArg1At(id));
			case KTemporaryVariable:
				scope.bindingOfTemporary(body.decodeTemporaryAt(body.exprArg0At(id)));
			default: null;
		};

	static function postfixIncrementId(typer:ExpressionTyper, body:AstBody, targetId:AstExprId, delta:Int,
			span:SourceSpan, scope:Scope):TypedExprId {
		var session = typer.session;
		// A static property is read and written through its accessors.
		if (isStaticPropertyId(typer, body, targetId, scope))
			return rewrittenPostfixIncrementId(typer, body.decodeExpression(targetId), delta, span, scope);
		var b = typer.bodyTyper.activeBuilder;
		var typedTargetId = typer.typeColumnarExpressionId(body, targetId, scope);
		var targetType = b.exprTypeAt(typedTargetId);
		if (sameType(targetType, TDynamic)
			|| storesOtherThanNumber(storedTypeId(typer, body, targetId, typedTargetId, scope)))
			return rewrittenPostfixIncrementId(typer, body.decodeExpression(targetId), delta, span, scope,
				isInstanceFieldTargetId(b, typedTargetId) || isMemberAccessorId(typer, body, targetId, scope));
		if (!sameType(targetType, TInt) && !sameType(targetType, TFloat)
			&& !targetType.match(TNativeScalar("f32"))
			&& !isSizedInteger(targetType))
			fail(DiagnosticCode.INCREMENT_TARGET, "Postfix increment requires a numeric target", span);
		var targetExprId = unwrapRepresentedFieldId(b, typedTargetId);
		var resultId:TypedExprId = switch b.exprKindAt(targetExprId) {
			case KLocal:
				b.emitPostfixLocalId(b.localAt(b.exprArg0At(targetExprId)), delta, targetType, span);
			case KCaptured if (ExpressionTyper.isCellCapture(scope, b.stringAt(b.exprArg0At(targetExprId)))):
				b.emitPostfixCapturedId(b.stringAt(b.exprArg0At(targetExprId)), delta, targetType, span);
			case KStaticField:
				var owner = b.stringAt(b.exprArg0At(targetExprId));
				var name = b.stringAt(b.exprArg1At(targetExprId));
				PropertyWriteRules.rejectStaticMutation(session, owner, name, span);
				FinalFieldRules.rejectStaticMutation(session, owner, name, span);
				var place = scope.places.staticField(owner, name, false);
				if (place != null)
					scope.invalidateExpression(place);
				b.emitPostfixStaticFieldId(owner, name, delta, targetType, span);
			case KField:
				var objectId:TypedExprId = b.exprArg0At(targetExprId);
				var objectType = b.exprTypeAt(objectId);
				var name = b.stringAt(b.exprArg1At(targetExprId));
				PropertyWriteRules.rejectInstanceMutation(session, objectType, name, span);
				var structureField = StructureProperties.find(objectType, name);
				if (structureField != null) {
					StructureProperties.requireWrite(structureField, span);
					if (StructureProperties.callsSetter(structureField))
						return rewrittenPostfixIncrementId(typer, body.decodeExpression(targetId), delta, span, scope,
							true);
				}
				FinalFieldRules.rejectInstanceMutationId(session, b, objectId, name, span);
				ValuePlaceRules.requireWritableId(session, b, objectId, span);
				StatementTyper.recordTypedefMutation(session, objectType, name, span);
				scope.invalidateField(name);
				b.emitPostfixFieldId(objectId, name, delta, targetType, span);
			case KIndex:
				FlowAnalysis.elementsStoredId(scope, b, b.exprArg0At(targetExprId));
				b.emitPostfixIndexId(b.exprArg0At(targetExprId), b.exprArg1At(targetExprId), delta, targetType,
					span);
			default:
				// An element an abstract reads and stores through `@:arrayAccess` methods.
				if (body.exprKindAt(targetId) == KIndex)
					return rewrittenPostfixIncrementId(typer, body.decodeExpression(targetId), delta, span, scope);
				// A property of an abstract or a class is read and written through its accessors.
				var property:Null<{object:AstExpression, field:String}> = switch body.exprKindAt(targetId) {
					case KMember:
						{
							object: body.decodeExpression(body.exprArg0At(targetId)),
							field: body.strings[body.exprArg1At(targetId)]
						};
					case KVariable:
						var name = body.strings[body.exprArg0At(targetId)];
						var variableSpan = body.exprSpanAt(targetId);
						if (!name.contains(".") && localAtColumnar(typer, body, targetId, scope) == null
							&& scope.receiverType() != null)
							{object: Variable("this", variableSpan), field: name};
						else if (!compiler.core.QualifiedName.parentOrEmpty(name).isEmpty())
							{
								object: Variable(compiler.core.QualifiedName.parentOrEmpty(name), variableSpan),
								field: compiler.core.QualifiedName.last(name)
							};
						else
							null;
					default: null;
				};
				if (property != null && isAccessorProperty(typer, property.object, property.field, scope))
					return rewrittenPostfixIncrementId(typer, Member(property.object, property.field, span), delta,
						span, scope, true);
				fail(DiagnosticCode.INCREMENT_TARGET, "Postfix increment target is not assignable", span);
				TypedExprId.NONE;
		};
		if (body.exprKindAt(targetId) == KVariable) {
			var local = localAtColumnar(typer, body, targetId, scope);
			if (local != null)
				scope.invalidateExpressionsForBinding(local);
		}
		return resultId;
	}

	/**
	 * A field read on a generic owner whose representation awaits elaboration (`TypeRepresentation.throughOwnerId`) arrives wrapped
	 * in `Represented(Reads)` whose view is the `KField`; unwrap it so `++`/`--` targets that field directly.
	 */
	static function unwrapRepresentedFieldId(b:TypedBodyBuilder, id:TypedExprId):TypedExprId
		return switch b.exprKindAt(id) {
			case KParameterOperation if (b.exprAuxAt(id) == 1):
				var op = b.exprParamOpAt(id);
				if (op == null) id else switch op {
					case Represented(decision) if (decision.shape.match(Reads(_, _))):
						var viewId:TypedExprId = b.poolAt(b.exprArg1At(id));
						b.exprKindAt(viewId) == KField ? viewId : id;
					default: id;
				};
			default: id;
		};

	/** Whether `id` reads an instance field (possibly through a narrowing/ABI cast or deferred generic representation). */
	static function isInstanceFieldTargetId(b:TypedBodyBuilder, id:TypedExprId):Bool
		return switch b.exprKindAt(id) {
			case KField: true;
			case KCast | KAbiCast | KParameterConversion: isInstanceFieldTargetId(b, b.exprArg0At(id));
			case KParameterOperation:
				var unwrapped = unwrapRepresentedFieldId(b, id);
				unwrapped != id && isInstanceFieldTargetId(b, unwrapped);
			default: false;
		};

	/**
	 * The type a place stores, not what flow narrowing has proved of its current value: after `count++` a `Null<Int>` local
	 * reads as an Int, but it still holds a `Null<Int>`.
	 */
	static function storedTypeId(typer:ExpressionTyper, body:AstBody, targetId:AstExprId, typedTargetId:TypedExprId,
			scope:Scope):CompilerType {
		if (body.exprKindAt(targetId) == KVariable) {
			var local = localAtColumnar(typer, body, targetId, scope);
			if (local != null)
				return scope.declaredTypeOf(local);
		}
		var b = typer.bodyTyper.activeBuilder;
		return switch b.exprKindAt(typedTargetId) {
			case KField:
				var objectId:TypedExprId = b.exprArg0At(typedTargetId);
				var name = b.stringAt(b.exprArg1At(typedTargetId));
				var field = typer.session.representation.resolveField(b.exprTypeAt(objectId), name,
					b.exprSpanAt(typedTargetId));
				storesOtherThanNumber(field.physical) ? field.physical : field.semantic;
			// A field or element flow has narrowed reads as a cast of what it stores, and an erased generic field reads through an ABI cast.
			// Do not unwrap a cast on a dynamic getter call (e.g. structure accessor): its result type is the property's semantic type, not Dynamic storage.
			case KCast | KAbiCast | KParameterConversion:
				var inner:TypedExprId = b.exprArg0At(typedTargetId);
				b.exprKindAt(inner) == KClosureCall ? b.exprTypeAt(typedTargetId)
					: storedTypeId(typer, body, targetId, inner, scope);
			case KParameterOperation:
				var unwrapped = unwrapRepresentedFieldId(b, typedTargetId);
				unwrapped != typedTargetId ? storedTypeId(typer, body, targetId, unwrapped, scope)
					: b.exprTypeAt(typedTargetId);
			default: b.exprTypeAt(typedTargetId);
		};
	}

	/** Whether a place stored as `type` holds its number boxed, so that `++` and `--` read and write it as `target = target + 1`. */
	static function storesOtherThanNumber(type:CompilerType):Bool
		return isNullableNumber(type) || FlowAnalysis.isDynamicStorage(type) || FlowAnalysis.isTypeParameter(type);

	/** A `Null<Int>` or `Null<Float>`, which `++` and `--` treat as the number, null as 0, as Haxe does. */
	static function isNullableNumber(type:CompilerType):Bool
		return switch type {
			case TNullable(TInt | TFloat): true;
			default: false;
		};

	static function isMemberAccessorId(typer:ExpressionTyper, body:AstBody, targetId:AstExprId, scope:Scope):Bool
		return switch body.exprKindAt(targetId) {
			case KMember:
				isAccessorProperty(typer, body.decodeExpression(body.exprArg0At(targetId)),
					body.strings[body.exprArg1At(targetId)], scope);
			default: false;
		};

	/** Whether `targetId` names a static property with an accessor (`ClassProperties`): `count`, `Counter.count`. */
	static function isStaticPropertyId(typer:ExpressionTyper, body:AstBody, targetId:AstExprId, scope:Scope):Bool {
		var session = typer.session;
		var place:Null<{owner:Null<String>, field:String}> = switch body.exprKindAt(targetId) {
			case KVariable:
				var name = body.strings[body.exprArg0At(targetId)];
				if (!name.contains("."))
					localAtColumnar(typer, body, targetId, scope) != null ? null : {
						owner: session.currentContext.lexicalOwner,
						field: name
					};
				else {
					{
						owner: classReference(typer,
							Variable(compiler.core.QualifiedName.parentOrEmpty(name), body.exprSpanAt(targetId)),
							scope),
						field: compiler.core.QualifiedName.last(name)
					};
				}
			case KMember if (body.exprKindAt(body.exprArg0At(targetId)) == KVariable):
				{
					owner: classReference(typer, body.decodeExpression(body.exprArg0At(targetId)), scope),
					field: body.strings[body.exprArg1At(targetId)]
				};
			default: null;
		};
		if (place == null || place.owner == null)
			return false;
		var found = typer.bodyTyper.findStaticFieldNullable(place.owner, place.field);
		return found != null && (ClassProperties.staticAccessor(session, found.owner, place.field, true) != null
			|| ClassProperties.staticAccessor(session, found.owner, place.field, false) != null);
	}

	static function typeReceiverId(typer:ExpressionTyper, object:AstExpression, scope:Scope):TypedExprId
		return switch object {
			case Variable(name, span, reference): typer.bodyTyper.typeVariableExpressionId(name, span, reference, scope,
				null, null, false, true);
			default: typer.bodyTyper.typeExpressionId(object, scope);
		};

	/** The class `object` names (`Counter`, `pack.Counter`), or null when it names a value or nothing. */
	static function classReference(typer:ExpressionTyper, object:AstExpression, scope:Scope):Null<String> {
		var session = typer.session;
		var mark = session.checkpoint();
		try {
			var b = typer.bodyTyper.activeBuilder,
				id = typeReceiverId(typer, object, scope);
			return b.exprKindAt(id) == KClassRef ? b.stringAt(b.exprArg0At(id)) : null;
		} catch (_:CompileError) {
			session.rewind(mark);
			return null;
		}
	}

	/**
	 * Whether `object.field` names a property with accessors: of an abstract (`AbstractProperties`), of a class instance
	 * (`ClassProperties`) or of an interface, whose variables are reached through its methods (`InterfaceProperties`). `object`
	 * may name no value at all.
	 */
	static function isAccessorProperty(typer:ExpressionTyper, object:AstExpression, field:String, scope:Scope):Bool {
		var session = typer.session;
		var mark = session.checkpoint();
		try {
			var b = typer.bodyTyper.activeBuilder,
				id = typeReceiverId(typer, object, scope),
				type = switch b.exprTypeAt(id) {
					case TNullable(element): element;
					case other: other;
				};
			return AbstractProperties.find(session, type, field) != null
				|| InterfaceProperties.find(session, type, field) != null
				|| ClassProperties.hasInstanceAccessor(session, type, field)
				|| StructureProperties.hasAccessorFor(type, field);
		} catch (_:CompileError) {
			session.rewind(mark);
			return false;
		}
	}

	/**
	 * `target++` on a Dynamic value or a nullable number: the value is the old one, and the target becomes it plus (or minus)
	 * one, `{ var old = target; target = old + 1; old }`, with the operators of the target's type (a nullable reads as its
	 * number there). With `stabilize`, a field's receiver is evaluated once, as an assignment's is.
	 */
	static function rewrittenPostfixIncrementId(typer:ExpressionTyper, target:AstExpression, delta:Int, span:SourceSpan,
			scope:Scope, stabilize:Bool = false):TypedExprId {
		var session = typer.session;
		var bindings:Array<AstStatement> = [];
		// An element's array and index are evaluated once, as for `values[i] += 1`.
		if (stabilize || target.match(Index(_, _, _))) {
			var stable = AssignmentTarget.stabilize(target, _ -> span, session.currentContext.temporaries);
			target = stable.target;
			bindings = stable.bindings;
		}
		var old = session.temporary("__haxeon_incremented"),
			// Adding keeps an Int an Int; subtracting would give a Float, as `target -= 1` does.
			updated = Add(TemporaryVariable(old, span),
				delta > 0 ? IntegerLiteral(1, span) : Negate(IntegerLiteral(1, span), span), span),
			store = switch target {
				case Variable(name, _): Assignment(name, updated, span);
				case Member(object, field, _): FieldAssignment(object, field, updated, span);
				case Index(array, offset, _): IndexAssignment(array, offset, updated, span);
				default:
					fail(DiagnosticCode.INCREMENT_TARGET, "Postfix increment target is not assignable", span);
					Assignment("", updated, span);
			};
		var statements = bindings.concat([TemporaryDeclaration(old, null, target, span), store]);
		return typer.bodyTyper.typeExpressionId(BlockExpression(statements, TemporaryVariable(old, span), span), scope);
	}

	/**
	 * Settles the type variables of an operator's operands: an empty one takes the other operand's type (both empty, Int, as
	 * Haxe's unify_int), and a filled one reads as the type it holds, as a recursive call's result does once a return fixed it
	 * or a map's value once a `set` did.
	 */
	static function settleOperandsId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId):Void {
		var b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		if (!compiler.types.Monomorphs.contains(lt) && !compiler.types.Monomorphs.contains(rt))
			return;
		var leftOpen = compiler.types.Monomorphs.isUnbound(lt),
			rightOpen = compiler.types.Monomorphs.isUnbound(rt);
		if (leftOpen && rightOpen) {
			compiler.types.Monomorphs.unify(lt, TInt);
			compiler.types.Monomorphs.unify(rt, TInt);
		} else if (leftOpen)
			compiler.types.Monomorphs.unify(lt, rt);
		else
			compiler.types.Monomorphs.unify(rt, lt);
		b.setExprTypeAt(leftId, compiler.types.Monomorphs.resolve(lt));
		b.setExprTypeAt(rightId, compiler.types.Monomorphs.resolve(rt));
	}

	static function arithmeticTypedId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, scope:Scope,
			add:Bool, span:SourceSpan, expected:Null<CompilerType>):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		settleOperandsId(typer, leftId, rightId);
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator2Id(add ? "+" : "-", leftId, rightId, span,
			scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		if (expected != null && isNumeric(typer, expected)) {
			if (b.exprTypeAt(leftId).match(TDynamic))
				leftId = bodyTyper.coerceId(leftId, expected, "arithmetic operand",
					DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
			if (b.exprTypeAt(rightId).match(TDynamic))
				rightId = bodyTyper.coerceId(rightId, expected, "arithmetic operand",
					DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		}
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		if (lt.match(TNever) && isNumeric(typer, rt)) {
			leftId = bodyTyper.coerceId(leftId, rt, "arithmetic operand");
			lt = b.exprTypeAt(leftId);
		}
		if (rt.match(TNever) && isNumeric(typer, lt)) {
			rightId = bodyTyper.coerceId(rightId, lt, "arithmetic operand");
			rt = b.exprTypeAt(rightId);
		}
		if (add && (isStringOperand(typer, lt) || isStringOperand(typer, rt))) {
			session.nullSafety.checkConcatenationId(b, leftId, rightId, span);
			leftId = StringConversion.convertId(session, leftId, bodyTyper, scope);
			rightId = StringConversion.convertId(session, rightId, bodyTyper, scope);
			return b.emitBinary(KAdd, leftId, rightId, TString, span);
		}
		var dimensional = DimensionalOps.typeAddSubId(session, bodyTyper, leftId, rightId, add, span, expected);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		leftId = ConversionResolver.plainValueId(leftId, bodyTyper, Operand(span));
		rightId = ConversionResolver.plainValueId(rightId, bodyTyper, Operand(span));
		var dynamicResult = dynamicOperation2Id(typer, add ? "add" : "sub", leftId, rightId, add ? TDynamic : TFloat,
			span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var paramOp = numericParamBinaryId(typer, leftId, rightId, add ? 0 : 1, span);
		if (paramOp != TypedExprId.NONE)
			return paramOp;
		if (!isNumeric(typer, b.exprTypeAt(leftId)) || !isNumeric(typer, b.exprTypeAt(rightId)))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Arithmetic requires matching numeric operands", span);
		var promoted = promoteNumericOperandsId(typer, leftId, rightId, span);
		return b.emitBinary(add ? KAdd : KSub, promoted.leftId, promoted.rightId, promoted.type, span);
	}

	static function numericTypedId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, scope:Scope,
			operation:Int, span:SourceSpan, ?expected:CompilerType):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		settleOperandsId(typer, leftId, rightId);
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator2Id(operation == 2 ? "*" : "/", leftId,
			rightId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var dimensional = DimensionalOps.typeMulDivId(session, bodyTyper, leftId, rightId, operation == 2, span,
			expected);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		leftId = ConversionResolver.plainValueId(leftId, bodyTyper, Operand(span));
		rightId = ConversionResolver.plainValueId(rightId, bodyTyper, Operand(span));
		var dynamicResult = dynamicOperation2Id(typer, operation == 2 ? "mul" : "div", leftId, rightId, TFloat, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var paramOp = numericParamBinaryId(typer, leftId, rightId, operation == 2 ? 2 : 3, span);
		if (paramOp != TypedExprId.NONE)
			return paramOp;
		if (!isNumeric(typer, b.exprTypeAt(leftId)) || !isNumeric(typer, b.exprTypeAt(rightId)))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Arithmetic requires matching numeric operands", span);
		var promoted = promoteNumericOperandsId(typer, leftId, rightId, span, operation != 2);
		return b.emitBinary(operation == 2 ? KMul : KDiv, promoted.leftId, promoted.rightId, promoted.type, span);
	}

	static function moduloTypedId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, scope:Scope,
			span:SourceSpan):TypedExprId {
		var bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		settleOperandsId(typer, leftId, rightId);
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator2Id("%", leftId, rightId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		leftId = ConversionResolver.plainValueId(leftId, bodyTyper, Operand(span));
		rightId = ConversionResolver.plainValueId(rightId, bodyTyper, Operand(span));
		var dynamicResult = dynamicOperation2Id(typer, "mod", leftId, rightId, TFloat, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var paramOp = numericParamBinaryId(typer, leftId, rightId, 4, span);
		if (paramOp != TypedExprId.NONE)
			return paramOp;
		if (!isNumeric(typer, b.exprTypeAt(leftId)) || !isNumeric(typer, b.exprTypeAt(rightId)))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Modulo requires matching numeric operands", span);
		var promoted = promoteNumericOperandsId(typer, leftId, rightId, span);
		if (TypeRelations.integerKind(promoted.type) != null)
			return b.emitBinary(KMod, promoted.leftId, promoted.rightId, promoted.type, span);
		var cLeft = bodyTyper.coerceId(promoted.leftId, TFloat, "numeric operand");
		var cRight = bodyTyper.coerceId(promoted.rightId, TFloat, "numeric operand");
		var mark = b.markExprs();
		b.pushExpr(cLeft);
		b.pushExpr(cRight);
		var argsStart = b.commitExprs(mark);
		var remainder = b.emitCallIds("__math_fmod", argsStart, 2, TFloat, span);
		return sameType(promoted.type, TFloat) ? remainder : b.emitCastId(remainder, promoted.type, span);
	}

	static function bitwiseTypedId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, scope:Scope,
			operation:Int, span:SourceSpan):TypedExprId {
		var bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		settleOperandsId(typer, leftId, rightId);
		var opSymbol = switch operation {
			case 0: "&";
			case 1: "^";
			case 2: "|";
			case 3: "<<";
			case 4: ">>";
			default: ">>>";
		};
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator2Id(opSymbol, leftId, rightId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		leftId = ConversionResolver.plainValueId(leftId, bodyTyper, Operand(span));
		rightId = ConversionResolver.plainValueId(rightId, bodyTyper, Operand(span));
		var dynName = switch operation {
			case 0: "bitAnd";
			case 1: "bitXor";
			case 2: "bitOr";
			case 3: "shiftLeft";
			case 4: "shiftRight";
			default: "unsignedShiftRight";
		};
		var dynamicResult = dynamicOperation2Id(typer, dynName, leftId, rightId, TInt, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftNumeric = numericRepresentation(typer, lt),
			rightNumeric = numericRepresentation(typer, rt);
		if (leftNumeric != null && !sameType(lt, leftNumeric)) {
			leftId = bodyTyper.coerceId(leftId, leftNumeric, "bitwise operand",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
			lt = b.exprTypeAt(leftId);
		}
		if (rightNumeric != null && !sameType(rt, rightNumeric)) {
			rightId = bodyTyper.coerceId(rightId, rightNumeric, "bitwise operand",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
			rt = b.exprTypeAt(rightId);
		}
		if (operation >= 3) {
			if (isIntegerTypeParameter(typer, lt)) {
				if (!sameType(rt, TInt) && TypeRelations.narrowIntegerRange(rt) == null)
					fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Shift counts must be Int values", span);
				rightId = bodyTyper.coerceId(rightId, TInt, "shift count",
					DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
				var mark = b.markExprs();
				b.pushExpr(leftId);
				b.pushExpr(rightId);
				var argsStart = b.commitExprs(mark);
				return b.emitParameterOperationIds(NumericBinary(5 + operation), argsStart, 2, lt, span);
			}
			if (!isIntegerOperand(lt))
				fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Shift operators require an integer value",
					span);
			if (!sameType(rt, TInt) && TypeRelations.narrowIntegerRange(rt) == null)
				fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Shift counts must be Int values", span);
			rightId = bodyTyper.coerceId(rightId, TInt, "shift count", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
			var shiftKind:TypedExprKind = switch operation {
				case 3: KShiftLeft;
				case 4: KShiftRight;
				default: KUnsignedShiftRight;
			};
			return b.emitBinary(shiftKind, leftId, rightId, lt, span);
		}
		if (operation == 1 && isIntegerTypeParameter(typer, lt) && b.exprKindAt(rightId) == KIntLiteral
			&& b.exprArg0At(rightId) == -1) {
			var mark = b.markExprs();
			b.pushExpr(leftId);
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericUnary(1), argsStart, 1, lt, span);
		}
		var intParamOp = integerParamBinaryId(typer, leftId, rightId, 5 + operation, span);
		if (intParamOp != TypedExprId.NONE)
			return intParamOp;
		if (!isIntegerOperand(lt) || !isIntegerOperand(rt))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Bitwise operators require integer operands", span);
		var sizedLiteralOperand = isSizedInteger(lt) ? sizedLiteralId(typer, rightId, lt) : TypedExprId.NONE;
		if (sizedLiteralOperand != TypedExprId.NONE) {
			rightId = sizedLiteralOperand;
			rt = b.exprTypeAt(rightId);
		} else {
			sizedLiteralOperand = isSizedInteger(rt) ? sizedLiteralId(typer, leftId, rt) : TypedExprId.NONE;
			if (sizedLiteralOperand != TypedExprId.NONE) {
				leftId = sizedLiteralOperand;
				lt = b.exprTypeAt(leftId);
			}
		}
		var operandType = integerOperationType(lt, rt, span);
		leftId = bodyTyper.coerceId(leftId, operandType, "bitwise operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		rightId = bodyTyper.coerceId(rightId, operandType, "bitwise operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		var opKind:TypedExprKind = switch operation {
			case 0: KBitAnd;
			case 1: KBitXor;
			case 2: KBitOr;
			default: throw new InternalError("Unknown bitwise operation");
		};
		return b.emitBinary(opKind, leftId, rightId, operandType, span);
	}

	static function comparisonTypedId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, scope:Scope,
			operation:Int, span:SourceSpan, symbol:Null<String>, reversed:Bool):TypedExprId {
		settleOperandsId(typer, leftId, rightId);
		var operatorSymbol = symbol != null ? symbol : operation == 0 ? "<" : operation == 1 ? "<=" : "==";
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator2Id(operatorSymbol, leftId, rightId, span,
			scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var dimensional = DimensionalOps.typeComparisonId(typer.session, typer.bodyTyper, leftId, rightId, operation,
			reversed, false, span);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		return compareTypedId(typer, leftId, rightId, operation, span, reversed, scope);
	}

	static function notEqualTypedId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, scope:Scope,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		settleOperandsId(typer, leftId, rightId);
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator2Id("!=", leftId, rightId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var dimensional = DimensionalOps.typeComparisonId(typer.session, typer.bodyTyper, leftId, rightId, 2, false,
			true, span);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		return b.emitUnary(KNot, compareTypedId(typer, leftId, rightId, 2, span, false, scope), TBool, span);
	}

	static function compareTypedId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, operation:Int,
			span:SourceSpan, reversed:Bool, ?scope:Scope):TypedExprId {
		if (operation == 2) {
			rejectEqualsOfItself(typer, leftId, rightId, span);
			var test = constructorComparisonId(typer, leftId, rightId, span, scope);
			if (test != TypedExprId.NONE)
				return test;
		} else {
			leftId = ConversionResolver.plainValueId(leftId, typer.bodyTyper, Operand(span));
			rightId = ConversionResolver.plainValueId(rightId, typer.bodyTyper, Operand(span));
		}
		var resultId = compareOperandsId(typer, leftId, rightId, operation, span, reversed);
		return operation == 2 ? enumValueComparisonId(typer, resultId) : resultId;
	}

	/** `==` on a struct calls its `equals`, so `this == other` inside that `equals` would call it again without end. */
	static function rejectEqualsOfItself(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):Void {
		var session = typer.session,
			b = typer.bodyTyper.activeBuilder,
			receiverId = isReceiverId(typer, leftId) ? leftId : isReceiverId(typer, rightId) ? rightId
				: TypedExprId.NONE;
		if (receiverId == TypedExprId.NONE
			|| !StringTools.endsWith(session.currentContext.sourceFunctionName, ".equals"))
			return;
		var type = b.exprTypeAt(receiverId);
		if (session.relations.isStruct(type) && usesOperatorEquality(typer, type))
			throw new CompileError(new Diagnostic(DiagnosticCode.LOGIC_OR_COMPARISON,
				'`==` on ${SemanticSignature.display(type)} calls its equals, so comparing `this` with `==` inside it never returns: compare the fields',
				span));
	}

	static function isReceiverId(typer:ExpressionTyper, id:TypedExprId):Bool {
		var b = typer.bodyTyper.activeBuilder;
		return b.exprKindAt(id) == KLocal && b.localAt(b.exprArg0At(id)) == TypedLocal.RECEIVER;
	}

	static function enumValueComparisonId(typer:ExpressionTyper, comparisonId:TypedExprId):TypedExprId {
		var session = typer.session, b = typer.bodyTyper.activeBuilder;
		if (b.exprKindAt(comparisonId) != KEqual)
			return comparisonId;
		var leftId:TypedExprId = b.exprArg0At(comparisonId);
		var rightId:TypedExprId = b.exprArg1At(comparisonId);
		if (isNullOperandId(typer, leftId) || isNullOperandId(typer, rightId))
			return comparisonId;
		var lt = b.exprTypeAt(leftId);
		var id = enumIdOf(lt);
		if (id == null || id != enumIdOf(b.exprTypeAt(rightId)))
			return comparisonId;
		var declaration = session.enumDecls.getById(id.symbol);
		if (declaration == null)
			return comparisonId;
		var payload = false;
		for (constructor in declaration.cases)
			if (constructor.params.length > 0)
				payload = true;
		if (!payload)
			return comparisonId;
		var span = b.exprSpanAt(comparisonId);
		if (!DeclaredConformance.has(session, lt, StdlibNames.EQUATABLE))
			fail(DiagnosticCode.CONFORMANCE, 'Enum "${id.name}" does not conform to Equatable', span);
		var helper = EnumEqualityGenerator.requestName(session, lt, span);
		var mark = b.markExprs();
		b.pushExpr(leftId);
		b.pushExpr(rightId);
		var argsStart = b.commitExprs(mark);
		return b.emitCallIds(helper, argsStart, 2, TBool, span);
	}

	static function constructorComparisonId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan, scope:Null<Scope>):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var literal = knownConstructorId(typer, rightId, scope), otherId = leftId;
		if (literal < 0) {
			literal = knownConstructorId(typer, leftId, scope);
			otherId = rightId;
		}
		var id = enumIdOf(b.exprTypeAt(otherId));
		if (literal < 0 || id == null || id != enumIdOf(b.exprTypeAt(otherId == leftId ? rightId : leftId)))
			return TypedExprId.NONE;
		var declaration = typer.session.enumDecls.getById(id.symbol);
		if (declaration == null)
			return TypedExprId.NONE;
		for (constructor in declaration.cases)
			if (constructor.params.length > 0)
				return constructorTestId(typer, otherId, literal, span);
		return TypedExprId.NONE;
	}

	static function constructorTestId(typer:ExpressionTyper, valueId:TypedExprId, index:Int,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		function indexIs(subjectId:TypedExprId):TypedExprId
			return b.emitBinary(KEqual, b.emitEnumIndexId(subjectId, span), b.emitIntLiteral(index, TInt, span),
				TBool, span);
		var vt = b.exprTypeAt(valueId);
		var element = switch vt {
			case TNullable(inner): inner;
			default: return indexIs(valueId);
		};
		var hasStmt = false, stmtId:compiler.types.TypedBody.TypedStmtId = 0, heldId = valueId;
		if (b.exprKindAt(valueId) != KLocal) {
			var name = new TypedLocal(typer.session.temporaryName('$' + 'constructor-test:'));
			stmtId = b.emitVarId(name, valueId, span);
			hasStmt = true;
			heldId = b.emitLocal(name, vt, span);
		}
		var absent = compareOperandsId(typer, heldId, b.emitNullLiteral(TNull, span), 2, span, false),
			present = b.emitUnary(KNot, absent, TBool, span),
			unwrapped = b.emitLocal(b.localAt(b.exprArg0At(heldId)), element, span),
			test = b.emitBinary(KAnd, present, indexIs(unwrapped), TBool, span);
		if (!hasStmt)
			return test;
		var mark = b.markStmts();
		b.pushStmt(stmtId);
		var start = b.commitStmts(mark);
		return b.emitBlockExpr(start, 1, test, TBool, span);
	}

	static function knownConstructorId(typer:ExpressionTyper, id:TypedExprId, scope:Null<Scope>):Int {
		var b = typer.bodyTyper.activeBuilder;
		return switch b.exprKindAt(id) {
			case KEnumLiteral: b.exprArg1At(id);
			case KEnumConstruct if (b.exprAuxAt(id) < 0): b.exprArg1At(id);
			case KLocal if (scope != null): scope.knownConstructor(b.localAt(b.exprArg0At(id)));
			case KStaticField: typer.callResolver.enums.staticFinalConstructor(b.stringAt(b.exprArg0At(id)),
				b.stringAt(b.exprArg1At(id)));
			default: -1;
		};
	}

	static function isNullOperandId(typer:ExpressionTyper, id:TypedExprId):Bool {
		var b = typer.bodyTyper.activeBuilder;
		if (b.exprTypeAt(id).match(TNull))
			return true;
		return switch b.exprKindAt(id) {
			case KNullLiteral: true;
			case KNullableWrap | KCast | KParameterConversion: isNullOperandId(typer, b.exprArg0At(id));
			case KParameterOperation if (b.exprAuxAt(id) == 1):
				var op = b.exprParamOpAt(id);
				op != null && op.match(Represented(_)) && isNullOperandId(typer, b.poolAt(b.exprArg1At(id)));
			default: false;
		};
	}

	static function abstractEqualityOperandId(typer:ExpressionTyper, operandId:TypedExprId):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var nullable = false, type = b.exprTypeAt(operandId);
		switch type {
			case TNullable(element):
				nullable = true;
				type = element;
			default:
		}
		return switch type {
			case TAbstract(name, _, representation)
				if (!typer.session.declarations.enumAbstracts.existsById(name.symbol)):
				switch representation {
					case TInt | TInt64 | TFloat | TBool | TString | TNativeScalar(_): TypedExprId.NONE;
					default: b.emitCastId(operandId, nullable ? TNullable(representation) : representation,
						b.exprSpanAt(operandId));
				}
			default: TypedExprId.NONE;
		};
	}

	static function equalAsId(typer:ExpressionTyper, type:CompilerType, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		if (DeclaredConformance.isEquatableInterface(typer.session, type)) {
			var helper = ValueEqualityGenerator.requestName(typer.session, type, span);
			var mark = b.markExprs();
			b.pushExpr(leftId);
			b.pushExpr(rightId);
			var argsStart = b.commitExprs(mark);
			return b.emitCallIds(helper, argsStart, 2, TBool, span);
		}
		return b.emitBinary(KEqual, leftId, rightId, TBool, span);
	}

	static function compareOperandsId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, operation:Int,
			span:SourceSpan, reversed:Bool):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		if (operation == 2 && TypeRelations.equals(lt, rt)) {
			var leftValue = abstractEqualityOperandId(typer, leftId),
				rightValue = abstractEqualityOperandId(typer, rightId);
			if (leftValue != TypedExprId.NONE && rightValue != TypedExprId.NONE)
				return compareOperandsId(typer, leftValue, rightValue, operation, span, reversed);
		}
		if (operation == 2 && !isNullOperandId(typer, leftId) && !isNullOperandId(typer, rightId)) {
			for (opType in [lt, rt]) {
				var valueType = switch opType {
					case TNullable(element): element;
					default: opType;
				};
				if (session.relations.isStruct(valueType) && !DeclaredConformance.supportsEquality(session, valueType))
					fail(DiagnosticCode.CONFORMANCE,
						'Struct "${compiler.semantic.SemanticSignature.display(valueType)}" does not conform to Equatable',
						span);
			}
		}
		if (operation != 2 && sameType(lt, TString) && sameType(rt, TString)) {
			var mark = b.markExprs();
			b.pushExpr(leftId);
			b.pushExpr(rightId);
			var argsStart = b.commitExprs(mark);
			var compareTarget = "__string_compare_full";
			if (session.signatureOf(StdlibNames.WASM_STRINGS_COMPARE) != null) {
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.WASM_STRINGS);
				compareTarget = StdlibNames.WASM_STRINGS_COMPARE;
			}
			var order = b.emitCallIds(compareTarget, argsStart, 2, TInt, span);
			var zero = b.emitIntLiteral(0, TInt, span);
			var first = reversed ? zero : order, second = reversed ? order : zero;
			return b.emitBinary(operation == 0 ? KLess : KLessEqual, first, second, TBool, span);
		}
		if (reversed) {
			var originalId = leftId;
			leftId = rightId;
			rightId = originalId;
			var originalType = lt;
			lt = rt;
			rt = originalType;
		}
		if (operation == 2) {
			var testedType = sameType(lt, TNull) ? rt : sameType(rt, TNull) ? lt : null;
			if (testedType != null && isTypeParameter(testedType)) {
				var mark = b.markExprs();
				b.pushExpr(leftId);
				b.pushExpr(rightId);
				var argsStart = b.commitExprs(mark);
				return b.emitParameterOperationIds(NullComparison, argsStart, 2, TBool, span);
			}
		}
		if (operation == 2 && ((sameType(lt, TNull) && !ExpressionTyper.isNullable(rt) && !rt.match(TNull)
			&& !TypeRelations.isReference(rt)) || (sameType(rt, TNull) && !ExpressionTyper.isNullable(lt)
			&& !lt.match(TNull) && !TypeRelations.isReference(lt))))
			return b.emitBoolLiteral(false, TBool, span);
		if (operation == 2 && ((sameType(lt, TNull) && session.relations.isStruct(rt))
			|| (sameType(rt, TNull) && session.relations.isStruct(lt))))
			return b.emitBoolLiteral(false, TBool, span);
		if (operation == 2) {
			if (sameType(lt, TNull) && ExpressionTyper.isNullable(rt)) {
				leftId = bodyTyper.coerceId(leftId, rt, "null comparison");
				lt = b.exprTypeAt(leftId);
			} else if (sameType(rt, TNull) && ExpressionTyper.isNullable(lt)) {
				rightId = bodyTyper.coerceId(rightId, lt, "null comparison");
				rt = b.exprTypeAt(rightId);
			}
		}
		if (operation == 2 && ExpressionTyper.isNullable(lt) && TypeRelations.equals(lt, rt)) {
			var declaredNullable = switch lt {
				case TNullable(element): session.relations.isStruct(element) || usesOperatorEquality(typer, element);
				default: false;
			};
			if ((session.relations.isNullableValueClass(lt) || declaredNullable) && !isNullOperandId(typer, leftId)
				&& !isNullOperandId(typer, rightId)) {
				var helper = ValueEqualityGenerator.requestName(session, lt, span);
				var mark = b.markExprs();
				b.pushExpr(leftId);
				b.pushExpr(rightId);
				var argsStart = b.commitExprs(mark);
				return b.emitCallIds(helper, argsStart, 2, TBool, span);
			}
			return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		}
		if (operation == 2) {
			var nullableElement:Null<CompilerType> = switch lt {
				case TNullable(element)
					if ((session.relations.isStruct(element) || usesOperatorEquality(typer, element))
					&& TypeRelations.equals(element, rt)): element;
				default: null;
			};
			if (nullableElement != null) {
				rightId = bodyTyper.coerceId(rightId, lt, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
				var helper = ValueEqualityGenerator.requestName(session, lt, span);
				var mark = b.markExprs();
				b.pushExpr(leftId);
				b.pushExpr(rightId);
				var argsStart = b.commitExprs(mark);
				return b.emitCallIds(helper, argsStart, 2, TBool, span);
			}
			nullableElement = switch rt {
				case TNullable(element)
					if ((session.relations.isStruct(element) || usesOperatorEquality(typer, element))
					&& TypeRelations.equals(element, lt)): element;
				default: null;
			};
			if (nullableElement != null) {
				leftId = bodyTyper.coerceId(leftId, rt, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
				var helper = ValueEqualityGenerator.requestName(session, rt, span);
				var mark = b.markExprs();
				b.pushExpr(leftId);
				b.pushExpr(rightId);
				var argsStart = b.commitExprs(mark);
				return b.emitCallIds(helper, argsStart, 2, TBool, span);
			}
		}
		if (operation == 2 && sameType(lt, TString) && sameType(rt, TString))
			return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		if (operation == 2 && sameType(lt, TBool) && sameType(rt, TBool))
			return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		if (operation == 2)
			switch [lt, rt] {
				case [TKeyPath(root, value, _), TKeyPath(otherRoot, otherValue, _)]
					if (TypeRelations.equals(root, otherRoot) && TypeRelations.equals(value, otherValue)):
					new AnonymousTypeRegistry(session).register(lt);
					return b.emitBinary(KEqual, b.emitField(leftId, "$key", TString, span),
						b.emitField(rightId, "$key", TString, span), TBool, span);
				default:
			}
		if (operation == 2 && TypeRelations.equals(lt, rt) && usesOperatorEquality(typer, lt)) {
			var helper = ValueEqualityGenerator.requestName(session, lt, span);
			var mark = b.markExprs();
			b.pushExpr(leftId);
			b.pushExpr(rightId);
			var argsStart = b.commitExprs(mark);
			return b.emitCallIds(helper, argsStart, 2, TBool, span);
		}
		if (operation == 2 && sameType(lt, TDynamic) != sameType(rt, TDynamic) && !isNullOperandId(typer, leftId)
			&& !isNullOperandId(typer, rightId)) {
			leftId = bodyTyper.coerceId(leftId, TDynamic, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			rightId = bodyTyper.coerceId(rightId, TDynamic, "equality comparison",
				DiagnosticCode.LOGIC_OR_COMPARISON);
			return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		}
		if (operation == 2 && session.relations.isAssignable(lt, rt)) {
			leftId = bodyTyper.coerceId(leftId, rt, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			return equalAsId(typer, rt, leftId, rightId, span);
		}
		if (operation == 2 && session.relations.isAssignable(rt, lt)) {
			rightId = bodyTyper.coerceId(rightId, lt, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			return equalAsId(typer, lt, leftId, rightId, span);
		}
		if (operation == 2) {
			// Either value as another type flow proved of it, where the ones they read as do not relate.
			var leftView = FlowAnalysis.convertibleViewId(b, leftId, rt, session.relations),
				rightView = leftView == leftId ? FlowAnalysis.convertibleViewId(b, rightId, lt,
					session.relations) : rightId;
			if (leftView != leftId || rightView != rightId)
				return compareOperandsId(typer, leftView, rightView, operation, span, false);
		}
		if (operation == 2 && ((sameType(lt, TNull) && TypeRelations.isReference(rt))
			|| (sameType(rt, TNull) && TypeRelations.isReference(lt)))) {
			if (sameType(lt, TNull))
				leftId = b.emitNullableWrapId(leftId, rt, b.exprSpanAt(leftId));
			else
				rightId = b.emitNullableWrapId(rightId, lt, b.exprSpanAt(rightId));
			return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		}
		if (operation == 2 && (sameType(lt, TNull) || sameType(rt, TNull))) {
			var nullableComparison = switch lt {
				case TNull: rt.match(TNullable(_));
				case TNullable(_): rt.match(TNull | TNullable(_));
				default: false;
			};
			if (nullableComparison)
				return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		}
		if (operation == 2 && TypeValues.descriptorKind(lt) != null
			&& TypeValues.descriptorKind(lt) == TypeValues.descriptorKind(rt))
			return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		if (operation == 2 && sameType(lt, rt))
			switch lt {
				case TDynamic, TNativeAbstract(_), TAbstract(_, _, _), TInstance(Class, _, []),
					TInstance(Interface, _, []), TInstance(Enum, _, _),
					TNullable(_), TArray(_), TIterator(_), TMap(_, _), TFunction(_, _, _), TAnonymous(_, _):
					return b.emitBinary(KEqual, leftId, rightId, TBool, span);
				default:
			}
		if (operation == 2) {
			var widenedRight = widenToNullableNumericId(typer, rightId, lt),
				widenedLeft = widenToNullableNumericId(typer, leftId, rt);
			if (widenedRight != TypedExprId.NONE)
				return b.emitBinary(KEqual, leftId, widenedRight, TBool, span);
			if (widenedLeft != TypedExprId.NONE)
				return b.emitBinary(KEqual, widenedLeft, rightId, TBool, span);
		}
		var dynamicOrder = dynamicOperation2Id(typer, operation == 0 ? "less" : "lessEqual", leftId, rightId, TBool,
			span, true);
		if (dynamicOrder != TypedExprId.NONE)
			return dynamicOrder;
		if (operation == 0 || operation == 1) {
			var paramOrder = numericParamOrderId(typer, leftId, rightId, operation == 0 ? 11 : 12, span);
			if (paramOrder != TypedExprId.NONE)
				return paramOrder;
		}
		if (!isNumeric(typer, lt) || !isNumeric(typer, rt))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Comparison requires matching numeric operands", span);
		var promoted = promoteNumericOperandsId(typer, leftId, rightId, span);
		return b.emitBinary(switch operation {
			case 0: KLess;
			case 1: KLessEqual;
			default: KEqual;
		}, promoted.leftId, promoted.rightId, TBool, span);
	}

	static function widenToNullableNumericId(typer:ExpressionTyper, valueId:TypedExprId,
			other:CompilerType):TypedExprId {
		var inner = switch other {
			case TNullable(element): element;
			default: return TypedExprId.NONE;
		};
		var bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		var literal = sizedLiteralId(typer, valueId, inner);
		if (literal != TypedExprId.NONE)
			valueId = literal;
		else if (!typer.session.relations.conversion(b.exprTypeAt(valueId), inner)
			.match(IntToFloat | IntToInt64 | Float32ToFloat | IntegerWidening))
			return TypedExprId.NONE;
		return bodyTyper.coerceId(bodyTyper.coerceId(valueId, inner, "numeric operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION), other,
			"equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
	}

	static function promoteNumericOperandsId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan, forceFloat:Bool = false):{
				leftId:TypedExprId,
				rightId:TypedExprId,
				type:CompilerType
			} {
		var bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		var leftNumeric = numericRepresentation(typer, b.exprTypeAt(leftId)),
			rightNumeric = numericRepresentation(typer, b.exprTypeAt(rightId));
		if (leftNumeric == null || rightNumeric == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				"Arithmetic requires numeric operands", span));
		var leftType:CompilerType = leftNumeric,
			rightType:CompilerType = rightNumeric;
		if (!sameType(leftType, rightType)) {
			var literal = sizedLiteralId(typer, rightId, leftType);
			if (literal != TypedExprId.NONE) {
				rightId = literal;
				rightType = leftType;
			} else {
				literal = sizedLiteralId(typer, leftId, rightType);
				if (literal != TypedExprId.NONE) {
					leftId = literal;
					leftType = rightType;
				}
			}
		}
		var single = TNativeScalar("f32");
		var leftInteger = TypeRelations.integerKind(leftType),
			rightInteger = TypeRelations.integerKind(rightType);
		var wide = leftInteger != null && leftInteger.bits == 64 ? leftType : (rightInteger != null
			&& rightInteger.bits == 64) ? rightType : null;
		var hasFloat32 = sameType(leftType, single) || sameType(rightType, single);
		var hasFloat = sameType(leftType, TFloat) || sameType(rightType, TFloat);
		if (wide != null && (hasFloat || hasFloat32))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'${SemanticSignature.display(wide)} and Float arithmetic requires an explicit conversion', span);
		var other = sameType(leftType, single) ? rightInteger : leftInteger;
		var type = if (leftInteger != null && rightInteger != null && (!forceFloat || wide != null))
			integerOperationType(leftType, rightType, span) else if (hasFloat32 && !hasFloat
			&& (sameType(leftType, rightType) || (other != null && other.bits <= 16)))
			single else TFloat;
		return {
			leftId: bodyTyper.coerceId(leftId, type, "numeric operand", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION),
			rightId: bodyTyper.coerceId(rightId, type, "numeric operand", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION),
			type: type
		};
	}

	static function sizedLiteralId(typer:ExpressionTyper, valueId:TypedExprId, type:CompilerType):TypedExprId {
		if (type.match(TNativeScalar("f32")))
			return float32LiteralId(typer, valueId);
		var number = integerLiteralValueId(typer, valueId);
		if (!isSizedInteger(type) || number == null)
			return TypedExprId.NONE;
		var b = typer.bodyTyper.activeBuilder;
		return !literalFits(number, type) ? TypedExprId.NONE : b.emitIntLiteral(number, type, b.exprSpanAt(valueId));
	}

	static function integerLiteralValueId(typer:ExpressionTyper, valueId:TypedExprId):Null<Int> {
		var b = typer.bodyTyper.activeBuilder;
		return switch b.exprKindAt(valueId) {
			case KIntLiteral: b.exprArg0At(valueId);
			case KNegate:
				var number = integerLiteralValueId(typer, b.exprArg0At(valueId));
				number == null ? null : -number;
			default: null;
		};
	}

	static function float32LiteralId(typer:ExpressionTyper, valueId:TypedExprId):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		return switch b.exprKindAt(valueId) {
			case KIntLiteral: b.emitFloatLiteral(b.exprArg0At(valueId), TNativeScalar("f32"), b.exprSpanAt(valueId));
			case KFloatLiteral: b.emitFloatLiteral(b.floatAt(b.exprArg0At(valueId)), TNativeScalar("f32"),
				b.exprSpanAt(valueId));
			case KNegate:
				var literal = float32LiteralId(typer, b.exprArg0At(valueId));
				literal == TypedExprId.NONE ? TypedExprId.NONE : b.emitUnary(KNegate, literal,
					b.exprTypeAt(literal), b.exprSpanAt(valueId));
			default: TypedExprId.NONE;
		};
	}

	/** Compare already-typed fields with the same operator resolution as a source-level `==`, emitting onto `bodyTyper.activeBuilder`. */
	static function compareKnownValuesId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var overloaded = typer.callResolver.abstracts.typeAbstractOperator2Id("==", leftId, rightId, span, new Scope());
		return overloaded != TypedExprId.NONE ? overloaded : compareTypedId(typer, leftId, rightId, 2, span, false);
	}

	/** The enum a plain or nullable enum type names, or null for any other type (an abstract over an enum included). */
	static function enumIdOf(type:CompilerType):Null<DeclarationId>
		return switch type {
			case TInstance(NominalKind.Enum, name, _): name;
			case TNullable(TInstance(NominalKind.Enum, name, _)): name;
			default: null;
		};

	static function usesOperatorEquality(typer:ExpressionTyper, type:CompilerType):Bool
		return switch type {
			case TArray(_) | TAnonymous(_, _): false;
			default: DeclaredConformance.usesEquality(typer.session, type);
		};

	/** `leftId == rightId`, one of them null, as the elaboration pass makes it for a type parameter's value at its representation. */
	static function nullComparisonId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):TypedExprId
		return compareOperandsId(typer, leftId, rightId, 2, span, false);

	static function isNumericTypeParameter(typer:ExpressionTyper, type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _):
				typer.session.relations.satisfiesConstraint(type, CompilerTypes.NUMERIC_INTERFACE);
			default: false;
		};

	static function isSignedTypeParameter(typer:ExpressionTyper, type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _):
				typer.session.relations.satisfiesConstraint(type, CompilerTypes.SIGNED_INTERFACE);
			default: false;
		};

	static function isIntegerTypeParameter(typer:ExpressionTyper, type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _):
				typer.session.relations.satisfiesConstraint(type, CompilerTypes.INTEGER_INTERFACE);
			default: false;
		};

	static function isFloatingTypeParameter(typer:ExpressionTyper, type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _):
				typer.session.relations.satisfiesConstraint(type, CompilerTypes.FLOATING_INTERFACE);
			default: false;
		};

	static function numericParamLiteralId(typer:ExpressionTyper, valueId:TypedExprId,
			paramType:CompilerType):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var span = b.exprSpanAt(valueId);
		return switch b.exprKindAt(valueId) {
			case KIntLiteral:
				var mark = b.markExprs();
				var argsStart = b.commitExprs(mark);
				b.emitParameterOperationIds(NumericIntLiteral(b.exprArg0At(valueId), paramType), argsStart, 0,
					paramType, span);
			case KFloatLiteral if (isFloatingTypeParameter(typer, paramType)):
				var mark = b.markExprs();
				var argsStart = b.commitExprs(mark);
				b.emitParameterOperationIds(NumericFloatLiteral(b.floatAt(b.exprArg0At(valueId)), paramType),
					argsStart, 0, paramType, span);
			case KNegate if (isSignedTypeParameter(typer, paramType)):
				var inner = numericParamLiteralId(typer, b.exprArg0At(valueId), paramType);
				if (inner == TypedExprId.NONE)
					TypedExprId.NONE;
				else {
					var mark = b.markExprs();
					b.pushExpr(inner);
					var argsStart = b.commitExprs(mark);
					b.emitParameterOperationIds(NumericUnary(0), argsStart, 1, paramType, span);
				}
			default: TypedExprId.NONE;
		};
	}

	static function numericParamBinaryId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, op:Int,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftParam = isNumericTypeParameter(typer, lt), rightParam = isNumericTypeParameter(typer, rt);
		if (!leftParam && !rightParam)
			return TypedExprId.NONE;
		if (!sameType(lt, rt)) {
			if (leftParam) {
				var lit = numericParamLiteralId(typer, rightId, lt);
				if (lit != TypedExprId.NONE) {
					rightId = lit;
					rt = lt;
				}
			} else if (rightParam) {
				var lit = numericParamLiteralId(typer, leftId, rt);
				if (lit != TypedExprId.NONE) {
					leftId = lit;
					lt = rt;
				}
			}
		}
		if (!sameType(lt, rt) || !isNumericTypeParameter(typer, lt))
			return TypedExprId.NONE;
		var mark = b.markExprs();
		b.pushExpr(leftId);
		b.pushExpr(rightId);
		var argsStart = b.commitExprs(mark);
		return b.emitParameterOperationIds(NumericBinary(op), argsStart, 2, lt, span);
	}

	static function integerParamBinaryId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, op:Int,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftParam = isIntegerTypeParameter(typer, lt), rightParam = isIntegerTypeParameter(typer, rt);
		if (!leftParam && !rightParam)
			return TypedExprId.NONE;
		if (!sameType(lt, rt)) {
			if (leftParam) {
				var lit = numericParamLiteralId(typer, rightId, lt);
				if (lit != TypedExprId.NONE) {
					rightId = lit;
					rt = lt;
				}
			} else if (rightParam) {
				var lit = numericParamLiteralId(typer, leftId, rt);
				if (lit != TypedExprId.NONE) {
					leftId = lit;
					lt = rt;
				}
			}
		}
		if (!sameType(lt, rt) || !isIntegerTypeParameter(typer, lt))
			return TypedExprId.NONE;
		var mark = b.markExprs();
		b.pushExpr(leftId);
		b.pushExpr(rightId);
		var argsStart = b.commitExprs(mark);
		return b.emitParameterOperationIds(NumericBinary(op), argsStart, 2, lt, span);
	}

	static function numericParamOrderId(typer:ExpressionTyper, leftId:TypedExprId, rightId:TypedExprId, op:Int,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftParam = isNumericTypeParameter(typer, lt), rightParam = isNumericTypeParameter(typer, rt);
		if (!leftParam && !rightParam)
			return TypedExprId.NONE;
		if (!sameType(lt, rt)) {
			if (leftParam) {
				var lit = numericParamLiteralId(typer, rightId, lt);
				if (lit != TypedExprId.NONE) {
					rightId = lit;
					rt = lt;
				}
			} else if (rightParam) {
				var lit = numericParamLiteralId(typer, leftId, rt);
				if (lit != TypedExprId.NONE) {
					leftId = lit;
					lt = rt;
				}
			}
		}
		if (!sameType(lt, rt) || !isNumericTypeParameter(typer, lt))
			return TypedExprId.NONE;
		var mark = b.markExprs();
		b.pushExpr(leftId);
		b.pushExpr(rightId);
		var argsStart = b.commitExprs(mark);
		return b.emitParameterOperationIds(NumericBinary(op), argsStart, 2, TBool, span);
	}

	static function elaborateNumericBinaryId(typer:ExpressionTyper, op:Int, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		if (isTypeParameter(lt) || isTypeParameter(rt)) {
			var mark = b.markExprs();
			b.pushExpr(leftId);
			b.pushExpr(rightId);
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericBinary(op), argsStart, 2, op >= 11 ? TBool : lt, span);
		}
		return switch op {
			case 0: b.emitBinary(KAdd, leftId, rightId, lt, span);
			case 1: b.emitBinary(KSub, leftId, rightId, lt, span);
			case 2: b.emitBinary(KMul, leftId, rightId, lt, span);
			case 3: b.emitBinary(KDiv, leftId, rightId, lt, span);
			case 4: moduloTypedId(typer, leftId, rightId, new Scope(), span);
			case 5: b.emitBinary(KBitAnd, leftId, rightId, lt, span);
			case 6: b.emitBinary(KBitXor, leftId, rightId, lt, span);
			case 7: b.emitBinary(KBitOr, leftId, rightId, lt, span);
			case 8: b.emitBinary(KShiftLeft, leftId, rightId, lt, span);
			case 9: b.emitBinary(KShiftRight, leftId, rightId, lt, span);
			case 10: b.emitBinary(KUnsignedShiftRight, leftId, rightId, lt, span);
			case 11: b.emitBinary(KLess, leftId, rightId, TBool, span);
			case 12: b.emitBinary(KLessEqual, leftId, rightId, TBool, span);
			default: throw new InternalError("Unknown numeric parameter binary operation");
		};
	}

	static function elaborateNumericUnaryId(typer:ExpressionTyper, op:Int, valueId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(valueId);
		if (isTypeParameter(vt)) {
			var mark = b.markExprs();
			b.pushExpr(valueId);
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericUnary(op), argsStart, 1, vt, span);
		}
		if (op == 0)
			return b.emitUnary(KNegate, valueId, vt, span);
		var maskId = switch vt {
			case TInt64, TNativeScalar("u64"): b.emitInt64Literal(-1, -1, vt, span);
			case TNativeScalar("u8"): b.emitIntLiteral(0xFF, vt, span);
			case TNativeScalar("u16"): b.emitIntLiteral(0xFFFF, vt, span);
			default: b.emitIntLiteral(-1, vt, span);
		};
		return b.emitBinary(KBitXor, valueId, maskId, vt, span);
	}

	static function elaborateNumericIntLiteralId(typer:ExpressionTyper, value:Int, target:CompilerType,
			span:SourceSpan):TypedExprId {
		target = compiler.types.Monomorphs.follow(target);
		var b = typer.bodyTyper.activeBuilder;
		if (isTypeParameter(target)) {
			var mark = b.markExprs();
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericIntLiteral(value, target), argsStart, 0, target, span);
		}
		if (target.match(TFloat))
			return b.emitFloatLiteral(value, TFloat, span);
		return ExpressionLiteralTyper.emitIntLiteralId(typer, value, target, span);
	}

	static function elaborateNumericFloatLiteralId(typer:ExpressionTyper, value:Float, target:CompilerType,
			span:SourceSpan):TypedExprId {
		target = compiler.types.Monomorphs.follow(target);
		var b = typer.bodyTyper.activeBuilder;
		if (isTypeParameter(target)) {
			var mark = b.markExprs();
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericFloatLiteral(value, target), argsStart, 0, target, span);
		}
		return ExpressionLiteralTyper.emitFloatLiteralId(typer, value, target, span);
	}

	static function isTypeParameter(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _): true;
			default: false;
		};

	static function numericRepresentation(typer:ExpressionTyper, type:CompilerType):Null<CompilerType>
		return switch type {
			case TInt, TInt64, TFloat, TNativeScalar("f32" | "i8" | "u8" | "i16" | "u16" | "u32" | "u64"): type;
			case TAbstract(_, _, representation) if (typer.session.relations.isAssignable(type, representation)):
				switch representation {
					case TInt, TInt64, TFloat: representation;
					default: null;
				};
			default: null;
		};

	static function isNumeric(typer:ExpressionTyper, type:CompilerType):Bool
		return numericRepresentation(typer, type) != null;

	/** Whether `type` is a sized integer type: Int8, UInt8, Int16, UInt16, UInt32 or UInt64, not Int or Int64. */
	static function isSizedInteger(type:CompilerType):Bool
		return TypeRelations.integerKind(type) != null && !sameType(type, TInt) && !sameType(type, TInt64);

	/** Whether the Int `value` is a value of the integer type `type`: an unsigned type holds no negative one. */
	static function literalFits(value:Int, type:CompilerType):Bool {
		var range = TypeRelations.narrowIntegerRange(type);
		return range != null ? value >= range.min && value <= range.max : !TypeRelations.isUnsignedInteger(type)
			|| value >= 0;
	}

	/** The type of an operation on the integer types `left` and `right` (TypeRelations.integerJoin), failing when none holds both. */
	static function integerOperationType(left:CompilerType, right:CompilerType, span:SourceSpan):CompilerType {
		var type = TypeRelations.integerJoin(left, right);
		if (type != null)
			return type;
		throw new CompileError(new Diagnostic(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
			'${SemanticSignature.display(left)} and ${SemanticSignature.display(right)} have no integer type that holds both: convert one explicitly',
			span));
	}

	/** Whether a bitwise operator takes `type`: an integer type. */
	static function isIntegerOperand(type:CompilerType):Bool
		return TypeRelations.integerKind(type) != null;

	/** Fails when the integer literal `value` is outside the sized integer type `type` it is typed as (ADR 0024). */
	static function requireFits(value:Int, type:CompilerType, span:SourceSpan):Void {
		if (literalFits(value, type))
			return;
		var range = TypeRelations.narrowIntegerRange(type),
			bounds = range != null ? '${range.min} to ${range.max}' : sameType(type,
				TNativeScalar("u32")) ? "0 to 4294967295" : "0 to 18446744073709551615";
		fail(DiagnosticCode.VALUE_CONVERSION,
			'Integer literal $value is outside the range of ${SemanticSignature.display(type)} ($bounds)', span);
	}

	static function isStringConvertible(typer:ExpressionTyper, type:CompilerType):Bool
		return StringConversion.isStringConvertible(typer.session, type);

	/** A `+` with an operand of this type concatenates: a String, or a nullable one. */
	static function isStringOperand(typer:ExpressionTyper, type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isStringConvertible(typer, inner);
			default: isStringConvertible(typer, type);
		};

	static function sameType(left:CompilerType, right:CompilerType):Bool
		return TypeRelations.equals(left, right);

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
