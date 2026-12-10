package compiler.types.typing;

import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.core.InternalError;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.ffi.HxiAbi;
import compiler.ffi.NativeLayout;
import compiler.semantic.SemanticSignature;
import compiler.types.NativeTypeDescriptor;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorField;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorDefault;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationData;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationArgument;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue.*;
import compiler.syntax.AssignmentTarget;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.ScopeMetadata;
import compiler.syntax.Ast.AstClass;
import compiler.syntax.Ast.AstField;
import compiler.syntax.Ast.AstAbstract;
import compiler.syntax.Ast.AstMapEntry;
import compiler.syntax.Ast.AstObjectField;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstSwitchExpressionCase;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstBody.AstExprKind;
import compiler.types.analysis.AstScan;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.Scope;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.NominalKind;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.TypedAst.TypedMapEntry;
import compiler.types.TypedAst.TypedObjectField;
import compiler.types.TypedAst.TypedSwitchExpressionCase;
import compiler.types.TypedAst.TypedSwitchCoverageCase;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations.ConversionPlan;
import compiler.types.TypeRelations;
import compiler.types.IterationProtocol;
import compiler.types.StructProperties;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.Scope.LocalBinding;
import compiler.core.StdlibNames;

/** Dispatches source expressions and owns their expression-specific typing rules. */
class ExpressionTyper {
	final session:TypingSession;
	final conversionResolver:ConversionResolver;
	final callResolver:CallResolver;
	final closureTyper:ClosureTyper;
	final anonymousTypeRegistry:AnonymousTypeRegistry;
	final bodyTyper:BodyTyping;
	var typedAnnotationValues:Map<String, Array<NativeTypeAnnotationData>> = [];

	public function new(session:TypingSession, conversionResolver:ConversionResolver, callResolver:CallResolver,
			closureTyper:ClosureTyper, anonymousTypeRegistry:AnonymousTypeRegistry, bodyTyper:BodyTyping) {
		this.session = session;
		this.conversionResolver = conversionResolver;
		this.callResolver = callResolver;
		this.closureTyper = closureTyper;
		this.anonymousTypeRegistry = anonymousTypeRegistry;
		this.bodyTyper = bodyTyper;
	}

	/**
	 * Dispatches each source expression to its focused typing rule or semantic resolver. A Loose null-safety body keeps the scope
	 * of what it types, whose facts the checker reads where the value is used (`NullSafety.isNullable`).
	 */
	public function typeExpression(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExpression {
		if (!session.hasBody() || session.currentContext.nullSafetyMode != Loose)
			return typeExpressionIn(expression, scope, expectedType, inferDynamicLambdaResult);
		var context = session.currentContext, outer = context.flowScope;
		context.flowScope = scope;
		var result = typeExpressionIn(expression, scope, expectedType, inferDynamicLambdaResult);
		context.flowScope = outer;
		return result;
	}

	public function typeColumnarExpressionId(body:AstBody, id:AstExprId, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExprId {
		if (!session.hasBody() || session.currentContext.nullSafetyMode != Loose)
			return typeColumnarExpressionInId(body, id, scope, expectedType, inferDynamicLambdaResult);
		var context = session.currentContext, outer = context.flowScope;
		context.flowScope = scope;
		var result = typeColumnarExpressionInId(body, id, scope, expectedType, inferDynamicLambdaResult);
		context.flowScope = outer;
		return result;
	}

	function typeColumnarExpressionInId(body:AstBody, id:AstExprId, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (expectedType != null && session.monomorphs.active())
			expectedType = compiler.types.Monomorphs.expectation(expectedType);
		var span = body.exprSpanAt(id);
		var kind = body.exprKindAt(id);
		return switch kind {
			case KAnnotatedExpression:
				var meta = AstBody.decodeScopeMetadata(body.exprArg0At(id));
				var innerId:AstExprId = body.exprArg1At(id);
				if (meta == NullableOnly && body.exprKindAt(innerId) == KConditional) {
					var condId:AstExprId = body.exprArg0At(innerId);
					if (body.exprKindAt(condId) == KEqual && body.exprKindAt(body.exprArg1At(condId)) == KNullLiteral
						&& !StructurePatterns.keepsNullBranch(b.exprTypeAt(typeColumnarExpressionId(body,
						body.exprArg0At(condId), scope))))
						return typeColumnarExpressionId(body, body.exprAuxAt(innerId), scope, expectedType,
							inferDynamicLambdaResult);
				}
				session.currentContext.scopeMetadata(meta, 1);
				var value:TypedExprId;
				try
					value = typeColumnarExpressionId(body, innerId, scope, expectedType, inferDynamicLambdaResult)
				catch (error:haxe.Exception) {
					session.currentContext.scopeMetadata(meta, -1);
					throw error;
				}
				session.currentContext.scopeMetadata(meta, -1);
				value;
			case KIntegerLiteral:
				var litExpected = expectedType;
				switch litExpected {
					case TNullable(element = TNativeScalar(_) | TInt64): litExpected = element;
					default:
				}
				var value = body.exprArg0At(id);
				if (litExpected != null && litExpected.match(TNativeScalar("f32")))
					b.emitFloatLiteral(value, litExpected, span);
				else {
					var type = switch litExpected {
						case TInt64: TInt64;
						case TNativeScalar(name) if (name != "f32"): litExpected;
						case _: TInt;
					};
					requireFits(value, type, span);
					b.emitIntLiteral(value, type, span);
				}
			case KFloatLiteral:
				var litExpected = expectedType;
				switch litExpected {
					case TNullable(element = TNativeScalar(_) | TInt64): litExpected = element;
					default:
				}
				var type = switch litExpected {
					case TNativeScalar("f32"): litExpected;
					case _: TFloat;
				};
				b.emitFloatLiteral(body.floats[body.exprArg0At(id)], type, span);
			case KStringLiteral:
				b.emitStringLiteral(body.strings[body.exprArg0At(id)], TString, span);
			case KBoolLiteral:
				b.emitBoolLiteral(body.exprArg0At(id) != 0, TBool, span);
			case KNullLiteral:
				b.emitNullLiteral(TNull, span);
			case KUnreachable:
				b.emitUnreachable(TNever, span);
			case KEmptyExpression:
				b.emitVoidLiteral(TVoid, span);
			case KErrorExpression:
				b.emitNullLiteral(TDynamic, span);
			case KVariable:
				bodyTyper.typeVariableExpressionId(body.strings[body.exprArg0At(id)], span,
					body.decodeReference(body.exprArg1At(id)), scope, expectedType);
			case KTemporaryVariable:
				var local = body.decodeTemporaryAt(body.exprArg0At(id));
				bodyTyper.typeBoundVariableId(scope.bindingOfTemporary(local), local.name, span, scope, expectedType);
			case KDeclaredVariable:
				bodyTyper.typeBoundVariableId(scope.bindingOf(body.exprArg1At(id)), body.strings[body.exprArg0At(id)],
					span, scope, expectedType);
			case KMember:
				bodyTyper.typeColumnarMemberId(body, id, scope);
			case KCall:
				bodyTyper.typeColumnarCallId(body, id, scope, expectedType);
			case KMethodCall:
				bodyTyper.typeColumnarMethodCallId(body, id, scope, expectedType);
			case KIndex:
				typeColumnarIndexId(body, id, scope);
			case KRange:
				typeColumnarRangeId(body, id, scope);
			case KCast:
				typeColumnarCastId(body, id, scope, expectedType);
			case KConditional:
				typeColumnarConditionalId(body, id, scope, expectedType);
			case KArrayLiteral:
				typeColumnarArrayLiteralId(body, id, scope, expectedType);
			case KMapLiteral:
				typeColumnarMapLiteralId(body, id, scope, expectedType);
			case KBlockExpression:
				bodyTyper.typeColumnarBlockExpressionId(body, id, scope, expectedType);
			case KNew:
				typeColumnarNewId(body, id, scope, expectedType);
			case KClosureCall:
				typeColumnarClosureCallId(body, id, scope, expectedType);
			case KPostfixIncrement:
				typeColumnarPostfixIncrementId(body, id, scope);
			case KHexBitsLiteral:
				var bits = body.exprArg0At(id);
				var litExpected = expectedType;
				switch litExpected {
					case TNullable(element = TNativeScalar(_) | TInt64): litExpected = element;
					default:
				}
				var wide = litExpected == null ? null : takesHexValue(compiler.types.Monomorphs.follow(litExpected));
				if (wide != null) {
					b.encodeExpr(unsignedHexLiteral(bits, wide, span));
				} else {
					var type = switch litExpected {
						case TInt64: TInt64;
						case TNativeScalar(name) if (name != "f32"): litExpected;
						case _: TInt;
					};
					requireFits(bits, type, span);
					b.emitIntLiteral(bits, type, span);
				}
			case KInt64Literal:
				var litExpected = expectedType;
				switch litExpected {
					case TNullable(element = TNativeScalar(_) | TInt64): litExpected = element;
					default:
				}
				var type = switch litExpected {
					case TNativeScalar("u64" | "i64"): litExpected;
					default: TInt64;
				};
				b.emitInt64Literal(body.exprArg0At(id), body.exprArg1At(id), type, span);
			case KNewArray:
				var lenId = typeColumnarExpressionId(body, body.exprArg1At(id), scope);
				if (!b.exprTypeAt(lenId).match(TInt))
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Array length must be Int", b.exprSpanAt(lenId));
				var loweredElement = bodyTyper.lowerType(body.typeAt(body.exprArg0At(id)), span);
				if (!(b.exprKindAt(lenId) == KIntLiteral && b.exprArg0At(lenId) == 0))
					callResolver.checkNewArrayElements(loweredElement, span);
				b.emitNewArrayId(loweredElement, lenId, CompilerTypes.array(loweredElement), span);
			case KNewMap:
				var loweredKey = bodyTyper.lowerType(body.typeAt(body.exprArg0At(id)), span),
					loweredValue = bodyTyper.lowerType(body.typeAt(body.exprArg1At(id)), span);
				DeclaredConformance.requireMapRuntime(session, loweredKey, loweredValue, span);
				b.emitNewMapId(loweredKey, loweredValue, CompilerTypes.map(loweredKey, loweredValue), span);
			case KCheckType:
				var targetType = bodyTyper.lowerType(body.typeAt(body.exprArg1At(id)), span);
				var vId = typeColumnarExpressionId(body, body.exprArg0At(id), scope, targetType);
				bodyTyper.coerceId(vId, targetType, "type check", DiagnosticCode.TYPE_CONSTRAINT, Cast(span));
			case KThrowExpression:
				b.emitThrowExprId(ThrownValue.ofId(session, bodyTyper, b,
					typeColumnarExpressionId(body, body.exprArg0At(id), scope), span), span);
			case KBreakExpression:
				if (session.currentContext.loopDepth == 0)
					fail(DiagnosticCode.LOOP_CONTROL, "break is only valid inside a loop", span);
				b.emitBreakExprId(span);
			case KContinueExpression:
				if (session.currentContext.loopDepth == 0)
					fail(DiagnosticCode.LOOP_CONTROL, "continue is only valid inside a loop", span);
				b.emitContinueExprId(span);
			case KNot:
				var vId = typeColumnarExpressionId(body, body.exprArg0At(id), scope);
				if (b.exprTypeAt(vId).match(TBool))
					b.emitUnary(KNot, vId, TBool, span);
				else
					b.encodeExpr(logicalNotTyped(b.decodeExpr(vId), span, scope));
			case KNegate if (expectedType == null || !isSizedInteger(expectedType)):
				var expected = (switch (expectedType) {
					case TInt64, TNativeScalar("f32"): expectedType;
					default: null;
				});
				var vId = typeColumnarExpressionId(body, body.exprArg0At(id), scope, expected);
				var vt = b.exprTypeAt(vId);
				if (vt.match(TInt) || vt.match(TFloat))
					b.emitUnary(KNegate, vId, vt, span);
				else
					b.encodeExpr(negateTyped(b.decodeExpr(vId), span, scope));
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual:
				var leftId:AstExprId = body.exprArg0At(id);
				var rightId:AstExprId = body.exprArg1At(id);
				if (body.exprKindAt(leftId) == KHexBitsLiteral || body.exprKindAt(rightId) == KHexBitsLiteral)
					typeExpressionInId(body.decodeExpression(id), scope, expectedType, inferDynamicLambdaResult);
				else switch kind {
					case KAdd:
						finishFastBinaryId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, KAdd, span, expectedType);
					case KSub:
						finishFastBinaryId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, KSub, span, expectedType);
					case KMul:
						finishFastBinaryId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, KMul, span, expectedType);
					case KDiv:
						finishFastDivId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, span);
					case KMod:
						finishFastBinaryId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, KMod, span, expectedType);
					case KBitAnd:
						finishFastBitwiseId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, 0, KBitAnd, span);
					case KBitXor:
						finishFastBitwiseId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, 1, KBitXor, span);
					case KBitOr:
						finishFastBitwiseId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, 2, KBitOr, span);
					case KShiftLeft:
						finishFastBitwiseId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, 3, KShiftLeft, span);
					case KShiftRight:
						finishFastBitwiseId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, 4, KShiftRight, span);
					case KUnsignedShiftRight:
						finishFastBitwiseId(typeColumnarExpressionId(body, leftId, scope),
							typeColumnarExpressionId(body, rightId, scope), scope, 5, KUnsignedShiftRight, span);
					case KLess:
						var lId = typeColumnarExpressionId(body, leftId, scope);
						finishFastOrderId(lId, typeColumnarExpressionId(body, rightId, scope, b.exprTypeAt(lId)), scope,
							0, KLess, false, span);
					case KLessEqual:
						var lId = typeColumnarExpressionId(body, leftId, scope);
						finishFastOrderId(lId, typeColumnarExpressionId(body, rightId, scope, b.exprTypeAt(lId)), scope,
							1, KLessEqual, false, span);
					case KGreater:
						var lId = typeColumnarExpressionId(body, leftId, scope);
						finishFastOrderId(lId, typeColumnarExpressionId(body, rightId, scope, b.exprTypeAt(lId)), scope,
							0, KLess, true, span);
					case KGreaterEqual:
						var lId = typeColumnarExpressionId(body, leftId, scope);
						finishFastOrderId(lId, typeColumnarExpressionId(body, rightId, scope, b.exprTypeAt(lId)), scope,
							1, KLessEqual, true, span);
					case KEqual:
						var lId = typeColumnarExpressionId(body, leftId, scope);
						finishFastEqualityId(lId, typeColumnarExpressionId(body, rightId, scope, b.exprTypeAt(lId)),
							scope, false, span);
					case KNotEqual:
						var lId = typeColumnarExpressionId(body, leftId, scope);
						finishFastEqualityId(lId, typeColumnarExpressionId(body, rightId, scope, b.exprTypeAt(lId)),
							scope, true, span);
					default:
						typeExpressionInId(body.decodeExpression(id), scope, expectedType, inferDynamicLambdaResult);
				}
			case KTextOf:
				var vId = typeColumnarExpressionId(body, body.exprArg0At(id), scope, TDynamic);
				if (b.exprTypeAt(vId).match(TString))
					vId;
				else
					b.encodeExpr(StringConversion.convert(session, b.decodeExpr(vId), bodyTyper, scope));
			case KObjectLiteral:
				typeColumnarObjectLiteralId(body, id, scope, expectedType);
			case KAnd | KOr:
				var isAnd = kind == KAnd;
				var lId = ConversionResolver.boolValueId(typeColumnarExpressionId(body, body.exprArg0At(id), scope),
					bodyTyper, Operand(span));
				if (!sameType(b.exprTypeAt(lId), TBool))
					fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical operators require Bool operands", span);
				var rightScope = FlowAnalysis.narrowedScopeId(scope, b, lId, isAnd, session.isPureCall);
				var rId = ConversionResolver.boolValueId(typeColumnarExpressionId(body, body.exprArg1At(id),
					rightScope), bodyTyper, Operand(span));
				if (!sameType(b.exprTypeAt(rId), TBool))
					fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical operators require Bool operands", span);
				b.emitBinary(isAnd ? KAnd : KOr, lId, rId, TBool, span);
			default:
				typeExpressionInId(body.decodeExpression(id), scope, expectedType, inferDynamicLambdaResult);
		};
	}

	static function hasColumnarNamedOrSpreadArgs(body:AstBody, start:Int, count:Int):Bool {
		for (i in 0...count)
			switch body.exprKindAt(body.poolAt(start + i)) {
				case KNamedArgument | KSpread: return true;
				default:
			}
		return false;
	}

	static function containsNullLiteralColumnar(body:AstBody, id:AstExprId):Bool
		return switch body.exprKindAt(id) {
			case KNullLiteral: true;
			case KConditional: containsNullLiteralColumnar(body, body.exprArg1At(id))
				|| containsNullLiteralColumnar(body, body.exprAuxAt(id));
			default: false;
		};

	static function isEmptyLiteralColumnar(body:AstBody, id:AstExprId):Bool
		return switch body.exprKindAt(id) {
			case KArrayLiteral | KMapLiteral: body.exprArg1At(id) == 0;
			default: false;
		};

	function typeColumnarIndexId(body:AstBody, id:AstExprId, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var arrExprId:AstExprId = body.exprArg0At(id);
		var offsetExprId:AstExprId = body.exprArg1At(id);
		var span = body.exprSpanAt(id);
		var arrId = typeColumnarExpressionId(body, arrExprId, scope);
		var arrType = b.exprTypeAt(arrId);
		switch arrType {
			case TArray(elem):
				var idxId = typeColumnarExpressionId(body, offsetExprId, scope);
				if (b.exprTypeAt(idxId).match(TInt))
					return b.emitIndexIds(arrId, idxId, elem, span);
				return b.encodeExpr(typeIndexOnTyped(b.decodeExpr(arrId), b.decodeExpr(idxId),
					body.decodeExpression(arrExprId), body.decodeExpression(offsetExprId), span, scope));
			case TMap(key, value):
				DeclaredConformance.requireMapRuntime(session, key, value, span);
				var idxId = typeColumnarExpressionId(body, offsetExprId, scope);
				var typedKeyId = bodyTyper.coerceId(idxId, key, "map key", DiagnosticCode.ASSIGNMENT_OR_BINDING,
					ParameterOf("get", "k"));
				var entry = FlowAnalysis.mapEntryPlaceId(b, arrId, typedKeyId, scope.places, false);
				var refined = entry == null ? null : scope.resolveExpression(entry);
				var resType = refined != null ? refined : CompilerTypes.nullable(value);
				return b.emitMapGetIds(arrId, typedKeyId, resType, span);
			default:
		}
		return b.encodeExpr(typeIndexOnTyped(b.decodeExpr(arrId), null, body.decodeExpression(arrExprId),
			body.decodeExpression(offsetExprId), span, scope));
	}

	function typeColumnarRangeId(body:AstBody, id:AstExprId, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var span = body.exprSpanAt(id);
		var sId = ConversionResolver.plainValueId(typeColumnarExpressionId(body, body.exprArg0At(id), scope, TInt),
			bodyTyper, Operand(span));
		var eId = ConversionResolver.plainValueId(typeColumnarExpressionId(body, body.exprArg1At(id), scope, TInt),
			bodyTyper, Operand(span));
		if (!b.exprTypeAt(sId).match(TInt) || !b.exprTypeAt(eId).match(TInt))
			fail(DiagnosticCode.INDEX_OR_ITERATION, "Range bounds must be Int values", span);
		return b.emitRangeId(sId, eId, CompilerTypes.ITERATOR_INT, span);
	}

	function typeColumnarCastId(body:AstBody, id:AstExprId, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var valExprId:AstExprId = body.exprArg0At(id);
		var typeId = body.exprArg1At(id);
		var target:Null<AstType> = typeId < 0 ? null : body.typeAt(typeId);
		var span = body.exprSpanAt(id);
		var targetType = target == null ? (expectedType == null ? TDynamic : expectedType) : bodyTyper.lowerType(target,
			span);
		var vId = typeColumnarExpressionId(body, valExprId, scope,
			target == null || isSizedInteger(targetType) ? null : targetType);
		if (target != null)
			session.nullSafety.checkConversionId(b, vId, targetType, Cast(span));
		var vt = b.exprTypeAt(vId);
		if (vt.match(TNever))
			return bodyTyper.coerceId(vId, targetType, "cast", DiagnosticCode.TYPE_CONSTRAINT);
		if (vt.match(TNull)) {
			if (session.relations.isAssignable(vt, targetType))
				return b.encodeExpr(coerceCastNull(b.decodeExpr(vId), targetType));
			vId = b.encodeExpr(coerceCastNull(b.decodeExpr(vId), TDynamic));
			vt = b.exprTypeAt(vId);
		}
		if (TypeRepresentation.mentionsTypeParameter(vt) || TypeRepresentation.mentionsTypeParameter(targetType))
			return b.emitParameterConversionId(vId, Cast, targetType, span, b.exprStableFlowAt(vId));
		if (TypeRelations.isUnsignedInteger(targetType) && TypeRelations.integerKind(vt) == null
			&& (sameType(vt, TFloat) || vt.match(TNativeScalar("f32")))) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.FLOAT_METHODS);
			var coerced = bodyTyper.coerceId(vId, TFloat, "cast", DiagnosticCode.TYPE_CONSTRAINT);
			var mark = b.markExprs();
			b.pushExpr(coerced);
			var argStart = b.commitExprs(mark);
			var bits = b.emitCallIds(StdlibNames.FLOAT_TO_UNSIGNED_BITS, argStart, 1, TInt64, span);
			return b.emitCastId(bits, targetType, span);
		}
		return conversionResolver.adaptFunctionId(b, vId, targetType, span);
	}

	function typeColumnarConditionalId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var predId:AstExprId = body.exprArg0At(id);
		var trueExprId:AstExprId = body.exprArg1At(id);
		var falseExprId:AstExprId = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		var condId = ConversionResolver.boolValueId(typeColumnarExpressionId(body, predId, scope, TBool), bodyTyper,
			Condition("if"));
		if (!sameType(b.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Conditional expression requires a Bool condition", span);
		var trueScope = FlowAnalysis.narrowedScopeId(scope, b, condId, true, session.isPureCall),
			falseScope = FlowAnalysis.narrowedScopeId(scope, b, condId, false, session.isPureCall),
			contextualType = expectedType;
		if (contextualType == null) {
			contextualType = bodyTyper.contextualColumnarExpressionType(body, trueExprId, trueScope);
			if (contextualType == null)
				contextualType = bodyTyper.contextualColumnarExpressionType(body, falseExprId, falseScope);
			if (contextualType != null && !isNullable(contextualType) && !contextualType.match(TNull)
				&& (containsNullLiteralColumnar(body, trueExprId) || containsNullLiteralColumnar(body, falseExprId)))
				contextualType = CompilerTypes.nullable(contextualType);
		}
		var earlyFalseId:TypedExprId = TypedExprId.NONE;
		if (contextualType == null && isEmptyLiteralColumnar(body, trueExprId)) {
			earlyFalseId = typeColumnarExpressionId(body, falseExprId, falseScope);
			var eft = b.exprTypeAt(earlyFalseId);
			if (!eft.match(TNull) && !eft.match(TNever))
				contextualType = eft;
		}
		var trueId = typeColumnarExpressionId(body, trueExprId, trueScope, contextualType),
			trueType = b.exprTypeAt(trueId),
			branchExpected = expectedType == null && !trueType.match(TNull) && !trueType.match(TNever)
				? (containsNullLiteralColumnar(body, falseExprId) ? CompilerTypes.nullable(trueType) : trueType)
				: expectedType,
			falseId = earlyFalseId != TypedExprId.NONE ? earlyFalseId : typeColumnarExpressionId(body, falseExprId,
				falseScope, branchExpected),
			resultType = expectedType == null ? commonConditionalType(trueType, b.exprTypeAt(falseId)) : expectedType;
		if (resultType == null)
			fail(DiagnosticCode.TYPE_CONSTRAINT, "Conditional branches must have matching types", span);
		trueId = branchResultId(trueId, resultType, "conditional branch");
		falseId = branchResultId(falseId, resultType, "conditional branch");
		scope.join(continuingPaths([trueScope, falseScope], [b.exprTypeAt(trueId), b.exprTypeAt(falseId)]));
		return b.emitConditional(condId, trueId, falseId, resultType, span);
	}

	function typeColumnarArrayLiteralId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var startSrc = body.exprArg0At(id), countSrc = body.exprArg1At(id);
		var span = body.exprSpanAt(id);
		if (expectedType != null)
			switch expectedType {
				case TArray(_) if (countSrc == 0):
					return b.emitArrayLiteralIds(0, 0, expectedType, span);
				case TArray(elem) if (!session.monomorphs.active() || !compiler.types.Monomorphs.contains(elem)):
					var mark = b.markExprs();
					for (i in 0...countSrc) {
						var vId = bodyTyper.coerceId(typeColumnarExpressionId(body, body.poolAt(startSrc + i), scope,
							elem), elem, "array element", DiagnosticCode.TYPE_CONSTRAINT, ArrayItem);
						b.pushExpr(vId);
					}
					var count = b.exprStack.length - mark;
					var start = b.commitExprs(mark);
					return b.emitArrayLiteralIds(start, count, expectedType, span);
				default:
			}
				else if (countSrc > 0) {
				var mark = b.markExprs();
				var elementType:Null<CompilerType> = null;
				for (i in 0...countSrc) {
					var vId = typeColumnarExpressionId(body, body.poolAt(startSrc + i), scope,
						(elementType != null && elementType.match(TNull)) ? null : elementType);
					var vt = b.exprTypeAt(vId);
					var joined = elementType == null ? vt : commonConditionalType(elementType, vt);
					if (joined == null) {
						b.exprStack.truncate(mark);
						fail(DiagnosticCode.TYPE_CONSTRAINT,
							"Array elements have incompatible types; use Array<Dynamic> for a mixed-type array",
							b.exprSpanAt(vId));
					}
					elementType = joined;
					b.pushExpr(vId);
				}
				if (elementType != null) {
					if (elementType.match(TNull)) {
						var variable = session.monomorphs.create("the element type of this array of nulls", span);
						if (variable != null)
							elementType = TNullable(variable);
					}
					for (i in mark...b.exprStack.length) {
						var rawId = b.exprStack[i];
						b.exprStack[i] = bodyTyper.coerceId(rawId, elementType, "array element",
							DiagnosticCode.TYPE_CONSTRAINT, ArrayItem);
					}
					var count = b.exprStack.length - mark;
					var start = b.commitExprs(mark);
					return b.emitArrayLiteralIds(start, count, CompilerTypes.array(elementType), span);
				}
			}
		return b.encodeExpr(typeArrayLiteral(body.decodeExpressions(startSrc, countSrc), span, scope, expectedType));
	}

	function typeColumnarObjectLiteralId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var startSrc = body.exprArg0At(id), countSrc = body.exprArg1At(id);
		var span = body.exprSpanAt(id);
		var objectExpected = objectLiteralExpectation(expectedType),
			expectedFields = anonymousFields(objectExpected),
			seen:Map<String, Bool> = [],
			fieldNames:Array<String> = [];
		var mark = b.markExprs();
		for (i in 0...countSrc) {
			var base = startSrc + i * 3;
			var fieldName = body.strings[body.poolAt(base)];
			var fieldSpan = body.extraSpanAt(body.poolAt(base + 2));
			if (seen.exists(fieldName)) {
				b.commitExprs(mark);
				fail(DiagnosticCode.DUPLICATE_PARAMETER_OR_FIELD, 'Duplicate object field "$fieldName"', fieldSpan);
			}
			seen.set(fieldName, true);
			var expectedField = anonymousField(expectedFields, fieldName);
			if (expectedFields != null && expectedField == null) {
				b.commitExprs(mark);
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Unexpected object field "$fieldName"', fieldSpan);
			}
			var fieldExpected = expectedField != null ? expectedField.type : objectExpected == null
				&& isDynamicExpectation(expectedType) ? TDynamic : null;
			var valId = typeColumnarExpressionId(body, body.poolAt(base + 1), scope, fieldExpected);
			if (expectedField != null)
				valId = bodyTyper.coerceId(valId, expectedField.type, 'object field "$fieldName"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(b.exprSpanAt(valId)));
			else if (b.exprTypeAt(valId).match(TNull))
				valId = bodyTyper.coerceId(valId, TDynamic, 'object field "$fieldName"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING);
			fieldNames.push(fieldName);
			b.pushExpr(valId);
		}
		if (expectedFields != null)
			for (field in expectedFields)
				if (!field.optional && !seen.exists(field.name)) {
					b.commitExprs(mark);
					fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Missing object field "${field.name}"', span);
				}
		var resolvedResult:CompilerType,
			isDynamic = objectExpected == null && (isDynamicExpectation(expectedType) || countSrc == 0);
		if (objectExpected == null) {
			var inferred:Array<AnonymousField> = [
				for (i in 0...countSrc) {
					name: fieldNames[i],
					type: b.exprTypeAt(b.exprStack[mark + i]),
					optional: false,
					isFinal: false
				}
			];
			inferred.sort((left, right) -> Reflect.compare(left.name, right.name));
			var open = isDynamic ? null : session.monomorphs.openStructure(inferred, span);
			resolvedResult = if (open != null) open;
			else if (isDynamic && mentionsOpenField(inferred)) TDynamic;
			else TAnonymous(anonymousTypeName(inferred), inferred);
		} else
			resolvedResult = objectExpected;
		var typeName = switch resolvedResult {
			case TAnonymous(name, _): name;
			default: "";
		};
		if (isDynamic)
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OBJECT);
		anonymousTypeRegistry.register(resolvedResult);
		var fieldValsStart = countSrc == 0 ? 0 : b.commitExprs(mark);
		return b.emitObjectLiteralIds(typeName, fieldNames, fieldValsStart, isDynamic,
			isDynamic ? TDynamic : resolvedResult, span);
	}

	function typeColumnarMapLiteralId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var startSrc = body.exprArg0At(id), countSrc = body.exprArg1At(id);
		var span = body.exprSpanAt(id);
		var expected = mapExpectation(expectedType),
			keyType = expected == null ? null : expected.key,
			valueType = expected == null ? null : expected.value;
		var mark = b.markExprs();
		for (i in 0...countSrc) {
			var base = startSrc + i * 3;
			var kId = typeColumnarExpressionId(body, body.poolAt(base), scope, keyType),
				vId = typeColumnarExpressionId(body, body.poolAt(base + 1), scope, valueType),
				resolvedKey:CompilerType,
				resolvedValue:CompilerType;
			if (keyType == null) {
				resolvedKey = b.exprTypeAt(kId);
				keyType = resolvedKey;
			} else
				resolvedKey = keyType;
			if (valueType == null) {
				resolvedValue = b.exprTypeAt(vId);
				valueType = resolvedValue;
			} else
				resolvedValue = valueType;
			b.pushExpr(bodyTyper.coerceId(kId, resolvedKey, "map key", DiagnosticCode.TYPE_CONSTRAINT,
				ParameterOf("set", "k")));
			b.pushExpr(bodyTyper.coerceId(vId, resolvedValue, "map value", DiagnosticCode.TYPE_CONSTRAINT,
				ParameterOf("set", "v")));
		}
		if (keyType == null && countSrc == 0)
			keyType = session.monomorphs.create("the key type of this empty map", span, true);
		if (valueType == null && countSrc == 0)
			valueType = session.monomorphs.create("the value type of this empty map", span, true);
		if (keyType == null || valueType == null) {
			b.commitExprs(mark);
			fail(DiagnosticCode.TYPE_CONSTRAINT, "An empty map literal requires an expected key and value type", span);
		}
		DeclaredConformance.requireMapRuntime(session, keyType, valueType, span);
		var pairsStart = countSrc == 0 ? 0 : b.commitExprs(mark);
		return b.emitMapLiteralIds(pairsStart, countSrc, CompilerTypes.map(keyType, valueType), span);
	}

	function typeColumnarNewId(body:AstBody, id:AstExprId, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var typeName = body.strings[body.exprArg0At(id)];
		var argStartSrc = body.exprArg1At(id), argCount = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		var decl = session.classDecls.get(typeName);
		if (decl != null && decl.isStruct != true && decl.isAbstract != true && decl.isExtern != true
			&& (decl.typeParameters == null || decl.typeParameters.length == 0)
			&& !session.declarations.abstracts.exists(typeName)
			&& !session.interfaceDecls.exists(typeName)
			&& !hasColumnarNamedOrSpreadArgs(body, argStartSrc, argCount)) {
			var ctorKey = typeName + ".new";
			var ctor = session.signatures.get(ctorKey);
			var hasCtor = ctor != null;
			var expectedCount = hasCtor ? ctor.arguments.length : 0;
			if (argCount == expectedCount && (!hasCtor || !hasRestArg(ctor))) {
				var ok = true;
				var argTypes:Null<Array<CompilerType>> = null;
				if (hasCtor && expectedCount > 0) {
					argTypes = bodyTyper.argumentTypesOf(ctor, TypingContext.EMPTY_SUBSTITUTIONS);
					if (argTypes.length != expectedCount)
						ok = false;
					else
						for (t in argTypes)
							if (t.match(TFunction(_, _, _))
								|| (session.monomorphs.active() && compiler.types.Monomorphs.contains(t))) {
								ok = false;
								break;
							}
				}
				if (ok) {
					MemberAccess.method(session, typeName, "new", span);
					var mark = b.markExprs();
					if (argTypes != null)
						for (i in 0...expectedCount) {
							var expected = argTypes[i];
							var argId = bodyTyper.coerceArgumentId(typeColumnarExpressionId(body,
								body.poolAt(argStartSrc + i), scope, expected), expected, ctorKey, i + 1);
							b.pushExpr(argId);
						}
					var argStart = b.commitExprs(mark);
					var implicitCtor = !hasCtor
						&& compiler.semantic.ImplicitConstructors.hasInstanceInitializers(decl);
					var resType:CompilerType = CompilerTypes.bareInstance(NominalKind.Class,
						DeclarationId.of(typeName));
					var resId = b.emitNewIds(typeName, hasCtor || implicitCtor, argStart, expectedCount, resType, span);
					if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
						session.invalidateUnknownCall(scope);
					return resId;
				}
			}
		}
		var constructed = callResolver.typeConstruction(typeName, [], body.decodeExpressions(argStartSrc, argCount),
			span, scope, expectedType, false);
		if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
			session.invalidateUnknownCall(scope);
		return b.encodeExpr(constructed);
	}

	function typeColumnarClosureCallId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var calleeExprId:AstExprId = body.exprArg0At(id);
		var argStartSrc = body.exprArg1At(id), argCount = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		var calleeKind = body.exprKindAt(calleeExprId);
		if (!hasColumnarNamedOrSpreadArgs(body, argStartSrc, argCount)
			&& (calleeKind == KVariable || calleeKind == KDeclaredVariable || calleeKind == KTemporaryVariable)) {
			var calleeId = typeColumnarExpressionId(body, calleeExprId, scope);
			var calleeType = b.exprTypeAt(calleeId);
			switch calleeType {
				case TFunction(paramTypes, resType, flags) if (paramTypes.length == argCount):
					var ok = true;
					for (i in 0...paramTypes.length) {
						var pt = paramTypes[i];
						if (pt.match(TFunction(_, _, _))
							|| (flags != null && i < flags.length && flags[i] != 0)
							|| (session.monomorphs.active() && compiler.types.Monomorphs.contains(pt))) {
							ok = false;
							break;
						}
					}
					if (ok && (!session.monomorphs.active() || !compiler.types.Monomorphs.contains(resType))) {
						session.nullSafety.checkCalleeId(b, calleeId);
						var mark = b.markExprs();
						for (i in 0...argCount) {
							var expected = paramTypes[i];
							var argId = bodyTyper.coerceArgumentId(typeColumnarExpressionId(body,
								body.poolAt(argStartSrc + i), scope, expected), expected, "closure", i + 1);
							b.pushExpr(argId);
						}
						var argStart = b.commitExprs(mark);
						session.invalidateUnknownCall(scope);
						scope.invalidateAllExpressions();
						return b.emitClosureCallIds(calleeId, argStart, argCount, resType, span);
					}
				default:
			}
		}
		return b.encodeExpr(callResolver.typeClosureCall(body.decodeExpression(calleeExprId),
			body.decodeExpressions(argStartSrc, argCount), span, scope, null, true, expectedType));
	}

	function typeColumnarPostfixIncrementId(body:AstBody, id:AstExprId, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var targetId:AstExprId = body.exprArg0At(id);
		var delta = body.exprArg1At(id);
		var span = body.exprSpanAt(id);
		var binding:Null<LocalBinding> = switch body.exprKindAt(targetId) {
			case KVariable:
				var name = body.strings[body.exprArg0At(targetId)];
				bodyTyper.referenceBinding(name, body.exprSpanAt(targetId), name, scope);
			case KDeclaredVariable:
				scope.bindingOf(body.exprArg1At(targetId));
			case KTemporaryVariable:
				scope.bindingOfTemporary(body.decodeTemporaryAt(body.exprArg0At(targetId)));
			default: null;
		};
		if (binding != null && !binding.receiver && binding.localFunction == null
			&& (binding.declared.match(TInt) || binding.declared.match(TFloat))
			&& scope.captureBinding(binding.source) == null) {
			scope.invalidateExpressionsForBinding(binding);
			return b.emitPostfixLocalId(binding.local, delta, binding.declared, span);
		}
		return b.encodeExpr(postfixIncrement(body.decodeExpression(targetId), delta, span, scope));
	}

	public function typeExpressionId(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExprId {
		if (!session.hasBody() || session.currentContext.nullSafetyMode != Loose)
			return typeExpressionInId(expression, scope, expectedType, inferDynamicLambdaResult);
		var context = session.currentContext, outer = context.flowScope;
		context.flowScope = scope;
		var result = typeExpressionInId(expression, scope, expectedType, inferDynamicLambdaResult);
		context.flowScope = outer;
		return result;
	}

	function typeExpressionInId(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (expectedType != null && session.monomorphs.active())
			expectedType = compiler.types.Monomorphs.expectation(expectedType);
		return switch expression {
			case AnnotatedExpression(NullableOnly, Conditional(Equal(value, NullLiteral(_), _), _, otherwise, _), _)
				if (!StructurePatterns.keepsNullBranch(b.exprTypeAt(typeExpressionId(value, scope)))):
				typeExpressionId(otherwise, scope, expectedType, inferDynamicLambdaResult);
			case AnnotatedExpression(metadata, inner, _):
				session.currentContext.scopeMetadata(metadata, 1);
				var value:TypedExprId;
				try
					value = typeExpressionId(inner, scope, expectedType, inferDynamicLambdaResult)
				catch (error:haxe.Exception) {
					session.currentContext.scopeMetadata(metadata, -1);
					throw error;
				}
				session.currentContext.scopeMetadata(metadata, -1);
				value;
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				StringLiteral(_, _), BoolLiteral(_, _), NullLiteral(_), Unreachable(_), EmptyExpression(_),
				ErrorExpression(_):
				typeLiteralId(expression, expectedType);
			case Variable(name, span, reference):
				bodyTyper.typeVariableExpressionId(name, span, reference, scope, expectedType);
			case TemporaryVariable(local, span):
				bodyTyper.typeBoundVariableId(scope.bindingOfTemporary(local), local.name, span, scope, expectedType);
			case DeclaredVariable(name, declaration, span):
				bodyTyper.typeBoundVariableId(scope.bindingOf(declaration), name, span, scope, expectedType);
			case Member(object, name, span):
				bodyTyper.typeMemberId(object, name, span, scope);
			case Index(array, offset, span):
				typeIndexId(array, offset, span, scope);
			case Range(start, rangeEnd, span):
				typeRangeId(start, rangeEnd, span, scope);
			case ArrayLiteral(values, span):
				typeArrayLiteralId(values, span, scope, expectedType);
			case MapLiteral(entries, span):
				typeMapLiteralId(entries, span, scope, expectedType);
			case NewArray(element, length, span):
				var lenId = typeExpressionId(length, scope);
				if (!b.exprTypeAt(lenId).match(TInt))
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Array length must be Int", b.exprSpanAt(lenId));
				var loweredElement = bodyTyper.lowerType(element, span);
				if (!(b.exprKindAt(lenId) == KIntLiteral && b.exprArg0At(lenId) == 0))
					callResolver.checkNewArrayElements(loweredElement, span);
				b.emitNewArrayId(loweredElement, lenId, CompilerTypes.array(loweredElement), span);
			case NewMap(key, value, span):
				var loweredKey = bodyTyper.lowerType(key, span),
					loweredValue = bodyTyper.lowerType(value, span);
				DeclaredConformance.requireMapRuntime(session, loweredKey, loweredValue, span);
				b.emitNewMapId(loweredKey, loweredValue, CompilerTypes.map(loweredKey, loweredValue), span);
			case Cast(value, target, span):
				typeCastId(value, target, span, scope, expectedType);
			case CheckType(value, type, span):
				var targetType = bodyTyper.lowerType(type, span);
				var vId = typeExpressionId(value, scope, targetType);
				bodyTyper.coerceId(vId, targetType, "type check", DiagnosticCode.TYPE_CONSTRAINT, Cast(span));
			case ThrowExpression(value, span):
				b.emitThrowExprId(ThrownValue.ofId(session, bodyTyper, b, typeExpressionId(value, scope), span), span);
			case PostfixIncrement(target, delta, span):
				typePostfixIncrementId(target, delta, span, scope);
			case New(typeName, arguments, span):
				typeNewId(typeName, arguments, span, scope, expectedType);
			case Call(name, arguments, span, reference):
				bodyTyper.typeCallId(name, arguments, span, reference, scope, expectedType);
			case ClosureCall(callee, arguments, span):
				typeClosureCallId(callee, arguments, span, scope, expectedType);
			case MethodCall(object, name, arguments, span):
				bodyTyper.typeMethodCallId(object, name, arguments, span, scope, expectedType);
			case BlockExpression(statements, result, span):
				bodyTyper.typeBlockExpressionId(statements, result, span, scope, expectedType);
			case BreakExpression(span):
				if (session.currentContext.loopDepth == 0)
					fail(DiagnosticCode.LOOP_CONTROL, "break is only valid inside a loop", span);
				b.emitBreakExprId(span);
			case ContinueExpression(span):
				if (session.currentContext.loopDepth == 0)
					fail(DiagnosticCode.LOOP_CONTROL, "continue is only valid inside a loop", span);
				b.emitContinueExprId(span);
			case Not(value, span):
				var vId = typeExpressionId(value, scope);
				if (b.exprTypeAt(vId).match(TBool))
					b.emitUnary(KNot, vId, TBool, span);
				else
					b.encodeExpr(logicalNotTyped(b.decodeExpr(vId), span, scope));
			case Negate(value, span) if (expectedType == null || !isSizedInteger(expectedType)):
				var expected = (switch (expectedType) {
					case TInt64, TNativeScalar("f32"): expectedType;
					default: null;
				});
				var vId = typeExpressionId(value, scope, expected);
				var vt = b.exprTypeAt(vId);
				if (vt.match(TInt) || vt.match(TFloat))
					b.emitUnary(KNegate, vId, vt, span);
				else
					b.encodeExpr(negateTyped(b.decodeExpr(vId), span, scope));
			case Add(left, right, span) if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBinaryId(left, right, scope, KAdd, span, expectedType);
			case Sub(left, right, span) if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBinaryId(left, right, scope, KSub, span, expectedType);
			case Mul(left, right, span) if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBinaryId(left, right, scope, KMul, span, expectedType);
			case Div(left, right, span) if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastDivId(left, right, scope, span);
			case Mod(left, right, span) if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBinaryId(left, right, scope, KMod, span, expectedType);
			case BitAnd(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBitwiseId(left, right, scope, 0, KBitAnd, span);
			case BitXor(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBitwiseId(left, right, scope, 1, KBitXor, span);
			case BitOr(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBitwiseId(left, right, scope, 2, KBitOr, span);
			case ShiftLeft(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBitwiseId(left, right, scope, 3, KShiftLeft, span);
			case ShiftRight(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBitwiseId(left, right, scope, 4, KShiftRight, span);
			case UnsignedShiftRight(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastBitwiseId(left, right, scope, 5, KUnsignedShiftRight, span);
			case Less(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastOrderId(left, right, scope, 0, KLess, false, span);
			case LessEqual(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastOrderId(left, right, scope, 1, KLessEqual, false, span);
			case Greater(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastOrderId(left, right, scope, 0, KLess, true, span);
			case GreaterEqual(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastOrderId(left, right, scope, 1, KLessEqual, true, span);
			case Equal(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastEqualityId(left, right, scope, false, span);
			case NotEqual(left, right, span)
				if (!left.match(HexBitsLiteral(_, _)) && !right.match(HexBitsLiteral(_, _))):
				fastEqualityId(left, right, scope, true, span);
			case And(left, right, span):
				logicalId(left, right, scope, true, span);
			case Or(left, right, span):
				logicalId(left, right, scope, false, span);
			case Conditional(predicate, whenTrue, whenFalse, span):
				typeConditionalId(predicate, whenTrue, whenFalse, span, scope, expectedType);
			default:
				b.encodeExpr(typeExpressionIn(expression, scope, expectedType, inferDynamicLambdaResult));
		};
	}

	function logicalNotTyped(typed:TypedExpression, span:SourceSpan, scope:Scope):TypedExpression {
		var overloaded = callResolver.typeAbstractOperator("!", [typed], span, scope);
		if (overloaded != null)
			return overloaded;
		typed = ConversionResolver.boolValue(typed, bodyTyper, Operand(span));
		if (!sameType(typed.type, TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical negation requires Bool", span);
		return new TypedExpression(TNot(typed), TBool, span);
	}

	function fastBinaryId(left:AstExpression, right:AstExpression, scope:Scope, kind:TypedExprKind, span:SourceSpan,
			expected:Null<CompilerType>):TypedExprId {
		return finishFastBinaryId(typeExpressionId(left, scope), typeExpressionId(right, scope), scope, kind, span,
			expected);
	}

	function finishFastBinaryId(lId:TypedExprId, rId:TypedExprId, scope:Scope, kind:TypedExprKind, span:SourceSpan,
			expected:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		if (lt.match(TInt) && rt.match(TInt))
			return b.emitBinary(kind, lId, rId, TInt, span);
		if (kind != KMod && lt.match(TFloat) && rt.match(TFloat))
			return b.emitBinary(kind, lId, rId, TFloat, span);
		if (kind == KAdd && lt.match(TString) && rt.match(TString))
			return b.emitBinary(KAdd, lId, rId, TString, span);
		var l = b.decodeExpr(lId), r = b.decodeExpr(rId);
		return b.encodeExpr(switch kind {
			case KAdd: arithmeticTyped(l, r, scope, true, span, expected);
			case KSub: arithmeticTyped(l, r, scope, false, span, expected);
			case KMul: numericTyped(l, r, scope, 2, span);
			case KMod: moduloTyped(l, r, scope, span);
			default: throw new InternalError("Unexpected binary kind");
		});
	}

	function fastDivId(left:AstExpression, right:AstExpression, scope:Scope, span:SourceSpan):TypedExprId {
		return finishFastDivId(typeExpressionId(left, scope), typeExpressionId(right, scope), scope, span);
	}

	function finishFastDivId(lId:TypedExprId, rId:TypedExprId, scope:Scope, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		if (lt.match(TFloat) && rt.match(TFloat))
			return b.emitBinary(KDiv, lId, rId, TFloat, span);
		if (lt.match(TInt) && rt.match(TInt))
			return b.emitBinary(KDiv, b.emitIntToFloatId(lId, b.exprSpanAt(lId)),
				b.emitIntToFloatId(rId, b.exprSpanAt(rId)), TFloat, span);
		return b.encodeExpr(numericTyped(b.decodeExpr(lId), b.decodeExpr(rId), scope, 3, span));
	}

	function logicalId(left:AstExpression, right:AstExpression, scope:Scope, isAnd:Bool,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lId = ConversionResolver.boolValueId(typeExpressionId(left, scope), bodyTyper, Operand(span));
		if (!sameType(b.exprTypeAt(lId), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical operators require Bool operands", span);
		var rightScope = FlowAnalysis.narrowedScopeId(scope, b, lId, isAnd, session.isPureCall);
		var rId = ConversionResolver.boolValueId(typeExpressionId(right, rightScope), bodyTyper, Operand(span));
		if (!sameType(b.exprTypeAt(rId), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical operators require Bool operands", span);
		return b.emitBinary(isAnd ? KAnd : KOr, lId, rId, TBool, span);
	}

	function typeConditionalId(predicate:AstExpression, whenTrue:AstExpression, whenFalse:AstExpression,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var condId = ConversionResolver.boolValueId(typeExpressionId(predicate, scope, TBool), bodyTyper,
			Condition("if"));
		if (!sameType(b.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Conditional expression requires a Bool condition", span);
		var trueScope = FlowAnalysis.narrowedScopeId(scope, b, condId, true, session.isPureCall),
			falseScope = FlowAnalysis.narrowedScopeId(scope, b, condId, false, session.isPureCall),
			contextualType = expectedType;
		if (contextualType == null) {
			contextualType = bodyTyper.contextualExpressionType(whenTrue, trueScope);
			if (contextualType == null)
				contextualType = bodyTyper.contextualExpressionType(whenFalse, falseScope);
			if (contextualType != null && !isNullable(contextualType) && !contextualType.match(TNull)
				&& (containsNullLiteral(whenTrue) || containsNullLiteral(whenFalse)))
				contextualType = CompilerTypes.nullable(contextualType);
		}
		var earlyFalseId:TypedExprId = TypedExprId.NONE;
		if (contextualType == null && isEmptyLiteral(whenTrue)) {
			earlyFalseId = typeExpressionId(whenFalse, falseScope);
			var eft = b.exprTypeAt(earlyFalseId);
			if (!eft.match(TNull) && !eft.match(TNever))
				contextualType = eft;
		}
		var trueId = typeExpressionId(whenTrue, trueScope, contextualType),
			trueType = b.exprTypeAt(trueId),
			branchExpected = expectedType == null && !trueType.match(TNull) && !trueType.match(TNever)
				? (containsNullLiteral(whenFalse) ? CompilerTypes.nullable(trueType) : trueType) : expectedType,
			falseId = earlyFalseId != TypedExprId.NONE ? earlyFalseId : typeExpressionId(whenFalse, falseScope,
				branchExpected),
			resultType = expectedType == null ? commonConditionalType(trueType, b.exprTypeAt(falseId)) : expectedType;
		if (resultType == null)
			fail(DiagnosticCode.TYPE_CONSTRAINT, "Conditional branches must have matching types", span);
		trueId = branchResultId(trueId, resultType, "conditional branch");
		falseId = branchResultId(falseId, resultType, "conditional branch");
		scope.join(continuingPaths([trueScope, falseScope], [b.exprTypeAt(trueId), b.exprTypeAt(falseId)]));
		return b.emitConditional(condId, trueId, falseId, resultType, span);
	}

	function branchResultId(valueId:TypedExprId, resultType:CompilerType, context:String):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(valueId);
		if (!resultType.match(TVoid) || vt.match(TVoid) || vt.match(TNever))
			return bodyTyper.coerceId(valueId, resultType, context, DiagnosticCode.TYPE_CONSTRAINT,
				Assignment(b.exprSpanAt(valueId)));
		var vSpan = b.exprSpanAt(valueId);
		var mark = b.markStmts();
		b.pushStmt(b.emitExpressionStmtId(valueId, vSpan));
		var start = b.commitStmts(mark);
		return b.emitBlockExpr(start, 1, b.emitVoidLiteral(TVoid, vSpan), TVoid, vSpan);
	}

	function fastBitwiseId(left:AstExpression, right:AstExpression, scope:Scope, operation:Int, kind:TypedExprKind,
			span:SourceSpan):TypedExprId {
		return finishFastBitwiseId(typeExpressionId(left, scope), typeExpressionId(right, scope), scope, operation,
			kind, span);
	}

	function finishFastBitwiseId(lId:TypedExprId, rId:TypedExprId, scope:Scope, operation:Int, kind:TypedExprKind,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (b.exprTypeAt(lId).match(TInt) && b.exprTypeAt(rId).match(TInt))
			return b.emitBinary(kind, lId, rId, TInt, span);
		return b.encodeExpr(bitwiseTyped(b.decodeExpr(lId), b.decodeExpr(rId), scope, operation, span));
	}

	function fastOrderId(left:AstExpression, right:AstExpression, scope:Scope, operation:Int, kind:TypedExprKind,
			reversed:Bool, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lId = typeExpressionId(left, scope);
		var rId = typeExpressionId(right, scope, b.exprTypeAt(lId));
		return finishFastOrderId(lId, rId, scope, operation, kind, reversed, span);
	}

	function finishFastOrderId(lId:TypedExprId, rId:TypedExprId, scope:Scope, operation:Int, kind:TypedExprKind,
			reversed:Bool, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		if ((lt.match(TInt) && rt.match(TInt)) || (lt.match(TFloat) && rt.match(TFloat)))
			return reversed ? b.emitBinary(kind, rId, lId, TBool, span) : b.emitBinary(kind, lId, rId, TBool, span);
		return b.encodeExpr(comparisonTyped(b.decodeExpr(lId), b.decodeExpr(rId), scope, operation, span,
			reversed ? (operation == 0 ? ">" : ">=") : null, reversed));
	}

	function fastEqualityId(left:AstExpression, right:AstExpression, scope:Scope, negated:Bool,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lId = typeExpressionId(left, scope);
		var rId = typeExpressionId(right, scope, b.exprTypeAt(lId));
		return finishFastEqualityId(lId, rId, scope, negated, span);
	}

	function finishFastEqualityId(lId:TypedExprId, rId:TypedExprId, scope:Scope, negated:Bool,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		var simple = (lt.match(TInt) && rt.match(TInt)) || (lt.match(TFloat) && rt.match(TFloat))
			|| (lt.match(TBool) && rt.match(TBool)) || (lt.match(TString) && rt.match(TString));
		if (!simple && sameType(lt, rt))
			switch lt {
				case TInstance(NominalKind.Class, name, []):
					var decl = session.classDecls.getById(name.symbol);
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
				case TInstance(NominalKind.Interface, _, []) | TArray(_) | TDynamic:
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
		var l = b.decodeExpr(lId), r = b.decodeExpr(rId);
		return b.encodeExpr(negated ? notEqualTyped(l, r, scope, span) : comparisonTyped(l, r, scope, 2, span, "==",
			false));
	}

	function typeIndexId(array:AstExpression, offset:AstExpression, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var arrId = typeExpressionId(array, scope);
		var arrType = b.exprTypeAt(arrId);
		switch arrType {
			case TArray(elem):
				var idxId = typeExpressionId(offset, scope);
				if (b.exprTypeAt(idxId).match(TInt))
					return b.emitIndexIds(arrId, idxId, elem, span);
				return b.encodeExpr(typeIndexOnTyped(b.decodeExpr(arrId), b.decodeExpr(idxId), array, offset, span,
					scope));
			default:
		}
		return b.encodeExpr(typeIndexOnTyped(b.decodeExpr(arrId), null, array, offset, span, scope));
	}

	function typeClosureCallId(callee:AstExpression, arguments:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (!hasNamedOrSpreadArgs(arguments)
			&& callee.match(Variable(_, _, _) | DeclaredVariable(_, _, _) | TemporaryVariable(_, _))) {
			var calleeId = typeExpressionId(callee, scope);
			var calleeType = b.exprTypeAt(calleeId);
			switch calleeType {
				case TFunction(paramTypes, resType, flags) if (paramTypes.length == arguments.length):
					var ok = true;
					for (i in 0...paramTypes.length) {
						var pt = paramTypes[i];
						if (pt.match(TFunction(_, _, _))
							|| (flags != null && i < flags.length && flags[i] != 0)
							|| (session.monomorphs.active() && compiler.types.Monomorphs.contains(pt))) {
							ok = false;
							break;
						}
					}
					if (ok && (!session.monomorphs.active() || !compiler.types.Monomorphs.contains(resType))) {
						session.nullSafety.checkCalleeId(b, calleeId);
						var mark = b.markExprs();
						for (i in 0...arguments.length) {
							var expected = paramTypes[i];
							var argId = bodyTyper.coerceArgumentId(typeExpressionId(arguments[i], scope, expected),
								expected, "closure", i + 1);
							b.pushExpr(argId);
						}
						var argStart = b.commitExprs(mark);
						session.invalidateUnknownCall(scope);
						scope.invalidateAllExpressions();
						return b.emitClosureCallIds(calleeId, argStart, arguments.length, resType, span);
					}
				default:
			}
			return b.encodeExpr(callResolver.typeClosureCall(callee, arguments, span, scope, null, true, expectedType));
		}
		return b.encodeExpr(callResolver.typeClosureCall(callee, arguments, span, scope, null, true, expectedType));
	}

	function typeRangeId(start:AstExpression, rangeEnd:AstExpression, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var sId = ConversionResolver.plainValueId(typeExpressionId(start, scope, TInt), bodyTyper, Operand(span));
		var eId = ConversionResolver.plainValueId(typeExpressionId(rangeEnd, scope, TInt), bodyTyper, Operand(span));
		if (!b.exprTypeAt(sId).match(TInt) || !b.exprTypeAt(eId).match(TInt))
			fail(DiagnosticCode.INDEX_OR_ITERATION, "Range bounds must be Int values", span);
		return b.emitRangeId(sId, eId, CompilerTypes.ITERATOR_INT, span);
	}

	function typeNewId(typeName:String, arguments:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var decl = session.classDecls.get(typeName);
		if (decl != null && decl.isStruct != true && decl.isAbstract != true && decl.isExtern != true
			&& (decl.typeParameters == null || decl.typeParameters.length == 0)
			&& !session.declarations.abstracts.exists(typeName)
			&& !session.interfaceDecls.exists(typeName)
			&& !hasNamedOrSpreadArgs(arguments)) {
			var ctorKey = typeName + ".new";
			var ctor = session.signatures.get(ctorKey);
			var hasCtor = ctor != null;
			var expectedCount = hasCtor ? ctor.arguments.length : 0;
			if (arguments.length == expectedCount && (!hasCtor || (ctor.isInline != true && !hasRestArg(ctor)))) {
				var ok = true;
				var argTypes:Null<Array<CompilerType>> = null;
				if (hasCtor && expectedCount > 0) {
					argTypes = bodyTyper.argumentTypesOf(ctor, TypingContext.EMPTY_SUBSTITUTIONS);
					if (argTypes.length != expectedCount)
						ok = false;
					else
						for (t in argTypes)
							if (t.match(TFunction(_, _, _))
								|| (session.monomorphs.active() && compiler.types.Monomorphs.contains(t))) {
								ok = false;
								break;
							}
				}
				if (ok) {
					MemberAccess.method(session, typeName, "new", span);
					var mark = b.markExprs();
					if (argTypes != null)
						for (i in 0...expectedCount) {
							var expected = argTypes[i];
							var argId = bodyTyper.coerceArgumentId(typeExpressionId(arguments[i], scope, expected),
								expected, ctorKey, i + 1);
							b.pushExpr(argId);
						}
					var argStart = b.commitExprs(mark);
					var implicitCtor = !hasCtor
						&& compiler.semantic.ImplicitConstructors.hasInstanceInitializers(decl);
					var resType:CompilerType = CompilerTypes.bareInstance(NominalKind.Class,
						DeclarationId.of(typeName));
					var id = b.emitNewIds(typeName, hasCtor || implicitCtor, argStart, expectedCount, resType, span);
					if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
						session.invalidateUnknownCall(scope);
					return id;
				}
			}
		}
		var constructed = callResolver.typeConstruction(typeName, [], arguments, span, scope, expectedType, false);
		if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
			session.invalidateUnknownCall(scope);
		return b.encodeExpr(constructed);
	}

	static function hasNamedOrSpreadArgs(arguments:Array<AstExpression>):Bool {
		for (arg in arguments)
			switch arg {
				case NamedArgument(_, _, _) | Spread(_, _): return true;
				default:
			}
		return false;
	}

	static function hasRestArg(fn:compiler.syntax.Ast.AstFunction):Bool {
		for (param in fn.arguments)
			if (RestArguments.isRest(param.type))
				return true;
		return false;
	}

	function typeCastId(value:AstExpression, target:Null<AstType>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var targetType = target == null ? (expectedType == null ? TDynamic : expectedType) : bodyTyper.lowerType(target,
			span);
		var vId = typeExpressionId(value, scope, target == null || isSizedInteger(targetType) ? null : targetType);
		if (target != null)
			session.nullSafety.checkConversionId(b, vId, targetType, Cast(span));
		var vt = b.exprTypeAt(vId);
		if (vt.match(TNever))
			return bodyTyper.coerceId(vId, targetType, "cast", DiagnosticCode.TYPE_CONSTRAINT);
		if (vt.match(TNull)) {
			if (session.relations.isAssignable(vt, targetType))
				return b.encodeExpr(coerceCastNull(b.decodeExpr(vId), targetType));
			vId = b.encodeExpr(coerceCastNull(b.decodeExpr(vId), TDynamic));
			vt = b.exprTypeAt(vId);
		}
		if (TypeRepresentation.mentionsTypeParameter(vt) || TypeRepresentation.mentionsTypeParameter(targetType))
			return b.emitParameterConversionId(vId, Cast, targetType, span, b.exprStableFlowAt(vId));
		if (TypeRelations.isUnsignedInteger(targetType) && TypeRelations.integerKind(vt) == null
			&& (sameType(vt, TFloat) || vt.match(TNativeScalar("f32")))) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.FLOAT_METHODS);
			var coerced = bodyTyper.coerceId(vId, TFloat, "cast", DiagnosticCode.TYPE_CONSTRAINT);
			var mark = b.markExprs();
			b.pushExpr(coerced);
			var argStart = b.commitExprs(mark);
			var bits = b.emitCallIds(StdlibNames.FLOAT_TO_UNSIGNED_BITS, argStart, 1, TInt64, span);
			return b.emitCastId(bits, targetType, span);
		}
		return conversionResolver.adaptFunctionId(b, vId, targetType, span);
	}

	function typePostfixIncrementId(target:AstExpression, delta:Int, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var binding:Null<LocalBinding> = switch target {
			case Variable(_, _): bodyTyper.localAt(target, scope);
			case DeclaredVariable(_, decl, _): scope.bindingOf(decl);
			case TemporaryVariable(local, _): scope.bindingOfTemporary(local);
			default: null;
		};
		if (binding != null && !binding.receiver && binding.localFunction == null
			&& (binding.declared.match(TInt) || binding.declared.match(TFloat))
			&& scope.captureBinding(binding.source) == null && !isStaticProperty(target, scope)) {
			scope.invalidateExpressionsForBinding(binding);
			return b.emitPostfixLocalId(binding.local, delta, binding.declared, span);
		}
		return b.encodeExpr(postfixIncrement(target, delta, span, scope));
	}

	function typeMapLiteralId(entries:Array<AstMapEntry>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var expected = mapExpectation(expectedType),
			keyType = expected == null ? null : expected.key,
			valueType = expected == null ? null : expected.value;
		var mark = b.markExprs();
		for (entry in entries) {
			var kId = typeExpressionId(entry.key, scope, keyType),
				vId = typeExpressionId(entry.value, scope, valueType),
				resolvedKey:CompilerType,
				resolvedValue:CompilerType;
			if (keyType == null) {
				resolvedKey = b.exprTypeAt(kId);
				keyType = resolvedKey;
			} else
				resolvedKey = keyType;
			if (valueType == null) {
				resolvedValue = b.exprTypeAt(vId);
				valueType = resolvedValue;
			} else
				resolvedValue = valueType;
			b.pushExpr(bodyTyper.coerceId(kId, resolvedKey, "map key", DiagnosticCode.TYPE_CONSTRAINT,
				ParameterOf("set", "k")));
			b.pushExpr(bodyTyper.coerceId(vId, resolvedValue, "map value", DiagnosticCode.TYPE_CONSTRAINT,
				ParameterOf("set", "v")));
		}
		if (keyType == null && entries.length == 0)
			keyType = session.monomorphs.create("the key type of this empty map", span, true);
		if (valueType == null && entries.length == 0)
			valueType = session.monomorphs.create("the value type of this empty map", span, true);
		if (keyType == null || valueType == null) {
			b.commitExprs(mark);
			fail(DiagnosticCode.TYPE_CONSTRAINT, "An empty map literal requires an expected key and value type", span);
		}
		DeclaredConformance.requireMapRuntime(session, keyType, valueType, span);
		var pairsStart = entries.length == 0 ? 0 : b.commitExprs(mark);
		return b.emitMapLiteralIds(pairsStart, entries.length, CompilerTypes.map(keyType, valueType), span);
	}

	function typeArrayLiteralId(values:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (expectedType != null)
			switch expectedType {
				case TArray(_) if (values.length == 0):
					return b.emitArrayLiteralIds(0, 0, expectedType, span);
				case TArray(elem) if (!session.monomorphs.active() || !compiler.types.Monomorphs.contains(elem)):
					var mark = b.markExprs();
					for (v in values) {
						var vId = bodyTyper.coerceId(typeExpressionId(v, scope, elem), elem, "array element",
							DiagnosticCode.TYPE_CONSTRAINT, ArrayItem);
						b.pushExpr(vId);
					}
					var count = b.exprStack.length - mark;
					var start = b.commitExprs(mark);
					return b.emitArrayLiteralIds(start, count, expectedType, span);
				default:
			}
				else if (values.length > 0) {
				var mark = b.markExprs();
				var elementType:Null<CompilerType> = null;
				for (v in values) {
					var vId = typeExpressionId(v, scope,
						(elementType != null && elementType.match(TNull)) ? null : elementType);
					var vt = b.exprTypeAt(vId);
					var joined = elementType == null ? vt : commonConditionalType(elementType, vt);
					if (joined == null) {
						b.exprStack.truncate(mark);
						fail(DiagnosticCode.TYPE_CONSTRAINT,
							"Array elements have incompatible types; use Array<Dynamic> for a mixed-type array",
							b.exprSpanAt(vId));
					}
					elementType = joined;
					b.pushExpr(vId);
				}
				if (elementType != null) {
					if (elementType.match(TNull)) {
						var variable = session.monomorphs.create("the element type of this array of nulls", span);
						if (variable != null)
							elementType = TNullable(variable);
					}
					for (i in mark...b.exprStack.length) {
						var rawId = b.exprStack[i];
						b.exprStack[i] = bodyTyper.coerceId(rawId, elementType, "array element",
							DiagnosticCode.TYPE_CONSTRAINT, ArrayItem);
					}
					var count = b.exprStack.length - mark;
					var start = b.commitExprs(mark);
					return b.emitArrayLiteralIds(start, count, CompilerTypes.array(elementType), span);
				}
			}
		return b.encodeExpr(typeArrayLiteral(values, span, scope, expectedType));
	}

	function typeLiteralId(expression:AstExpression, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		switch expectedType {
			case TNullable(element = TNativeScalar(_) | TInt64): expectedType = element;
			default:
		}
		return switch expression {
			case IntegerLiteral(value, span) if (expectedType != null && expectedType.match(TNativeScalar("f32"))):
				b.emitFloatLiteral(value, expectedType, span);
			case IntegerLiteral(value, span):
				var type = switch expectedType {
					case TInt64: TInt64;
					case TNativeScalar(name) if (name != "f32"): expectedType;
					case _: TInt;
				};
				requireFits(value, type, span);
				b.emitIntLiteral(value, type, span);
			case HexBitsLiteral(bits, span):
				var wide = expectedType == null ? null : takesHexValue(compiler.types.Monomorphs.follow(expectedType));
				wide != null ? b.encodeExpr(unsignedHexLiteral(bits, wide, span)) : typeLiteralId(IntegerLiteral(bits,
					span), expectedType);
			case Int64Literal(value, span):
				b.encodeExpr(typeInt64Literal(value, expectedType, span));
			case FloatLiteral(value, span):
				var type = switch expectedType {
					case TNativeScalar("f32"): expectedType;
					case _: TFloat;
				};
				b.emitFloatLiteral(value, type, span);
			case StringLiteral(value, span): b.emitStringLiteral(value, TString, span);
			case BoolLiteral(value, span): b.emitBoolLiteral(value, TBool, span);
			case NullLiteral(span): b.emitNullLiteral(TNull, span);
			case Unreachable(span): b.emitUnreachable(TNever, span);
			case EmptyExpression(span): b.emitVoidLiteral(TVoid, span);
			case ErrorExpression(span): b.emitNullLiteral(TDynamic, span);
			default: throw new InternalError("ExpressionTyper.typeLiteralId requires a literal expression");
		};
	}

	function typeExpressionIn(expression:AstExpression, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExpression {
		// An expected type that is an empty type variable expects its hint, if a later use gave it one; a filled one is the type
		// it holds.
		if (expectedType != null && session.monomorphs.active())
			expectedType = compiler.types.Monomorphs.expectation(expectedType);
		var result = switch expression {
			case AnnotatedExpression(NullableOnly, Conditional(Equal(value, NullLiteral(_), _), _, otherwise, _), _)
				if (!StructurePatterns.keepsNullBranch(bodyTyper.typeExpression(value, scope).type)):
				bodyTyper.typeExpression(otherwise, scope, expectedType, inferDynamicLambdaResult);
			case AnnotatedExpression(metadata, inner, _):
				session.currentContext.scopeMetadata(metadata, 1);
				var value:TypedExpression;
				try
					value = bodyTyper.typeExpression(inner, scope, expectedType, inferDynamicLambdaResult)
				catch (error:haxe.Exception) {
					session.currentContext.scopeMetadata(metadata, -1);
					throw error;
				}
				session.currentContext.scopeMetadata(metadata, -1);
				value;
			case IntegerLiteral(_, _), HexBitsLiteral(_, _), Int64Literal(_, _), FloatLiteral(_, _),
				StringLiteral(_, _), BoolLiteral(_, _),
				NullLiteral(_), Unreachable(_), EmptyExpression(_),
				ErrorExpression(_):
				typeLiteral(expression, expectedType);
			case Variable(name, span, reference): bodyTyper.typeVariableExpression(name, span, reference, scope,
				expectedType);
			case TemporaryVariable(local, span):
				bodyTyper.typeBoundVariable(scope.bindingOfTemporary(local), local.name, span, scope, expectedType);
			case DeclaredVariable(name, declaration, span):
				bodyTyper.typeBoundVariable(scope.bindingOf(declaration), name, span, scope, expectedType);
			case Lambda(arguments, body, identity, span): closureTyper.typeLambda(arguments, body, identity, span,
				scope,
				expectedType, inferDynamicLambdaResult, session.currentContext);
			case Member(object, name, span): bodyTyper.typeMember(object, name, span, scope);
			case Add(left, right, span): arithmetic(left, right, scope, true, span, expectedType);
			case Sub(left, right, span): arithmetic(left, right, scope, false, span, expectedType);
			case Mul(left, right, span): numeric(left, right, scope, 2, span);
			case Div(left, right, span): numeric(left, right, scope, 3, span);
			case Mod(left, right, span): modulo(left, right, scope, span);
			case BitAnd(left, right, span): bitwise(left, right, scope, 0, span);
			case BitXor(left, right, span): bitwise(left, right, scope, 1, span);
			case BitOr(left, right, span): bitwise(left, right, scope, 2, span);
			case ShiftLeft(left, right, span): bitwise(left, right, scope, 3, span);
			case ShiftRight(left, right, span): bitwise(left, right, scope, 4, span);
			case UnsignedShiftRight(left, right, span): bitwise(left, right, scope, 5, span);
			case Negate(value, span): negate(value, span, scope, expectedType);
			case Less(left, right, span): comparison(left, right, scope, 0, span);
			case LessEqual(left, right, span): comparison(left, right, scope, 1, span);
			case Greater(left, right, span): comparison(left, right, scope, 0, span, ">", true);
			case GreaterEqual(left, right, span): comparison(left, right, scope, 1, span, ">=", true);
			case Equal(left, right, span): comparison(left, right, scope, 2, span);
			case NotEqual(left, right, span): notEqual(left, right, scope, span);
			case Not(value, span): logicalNot(value, span, scope);
			case And(left, right, span): logical(left, right, scope, true, span);
			case Or(left, right, span): logical(left, right, scope, false, span);
			case Conditional(predicate, whenTrue, whenFalse, span):
				typeConditional(predicate, whenTrue, whenFalse, span, scope, expectedType);
			case BlockExpression(statements, result, span): bodyTyper.typeBlockExpression(statements, result, span,
				scope,
				expectedType);
			case ThrowExpression(value, span): throwExpression(value, span, scope);
			case Propagate(value, span): propagate(value, span, scope, expectedType);
			case BreakExpression(span): loopJump(true, span);
			case ContinueExpression(span): loopJump(false, span);
			case Capture(_, _, span):
				fail(DiagnosticCode.PATTERN_OR_DEFER,
					"A capture `name = pattern` binds only where the pattern itself is matched", span);
				null;
			case Spread(_, span):
				fail(DiagnosticCode.CALL_FORM, "A spread `...values` passes a rest argument, as a call's last argument",
					span);
				null;
			case NamedArgument(name, _, span):
				fail(DiagnosticCode.CALL_FORM,
					'A named argument `$name:` passes a declared function\'s parameter; this call has no parameter names',
					span);
				null;
			case DefaultArgument(_):
				throw new InternalError("A default argument placeholder reached expression typing");
			case Extractor(_, _, span):
				fail(DiagnosticCode.PATTERN_OR_DEFER,
					"An extractor `expression => pattern` matches only as a switch case", span);
				null;
			case Cast(value, target, span): typeCast(value, target, span, scope, expectedType);
			case CheckType(value, type, span): typeCheckType(value, type, span, scope);
			case IsType(value, NamedType(name), span): callResolver.typeTypeTest(value, name, false, span, scope);
			case IsType(_, _, _): throw new InternalError("`is` is parsed with a type name");
			// Dynamic is the expected type, as for a value of any type, so mixed branches such as `cond ? "a" : 1` still join.
			case TextOf(value, _): StringConversion.convert(session, bodyTyper.typeExpression(value, scope, TDynamic),
				bodyTyper,
				scope);
			case PostfixIncrement(target, delta, span): postfixIncrement(target, delta, span, scope);
			case AssignmentValue(store, span): bodyTyper.typeAssignmentValue(store, span, scope);
			case SwitchExpression(subject, cases, defaultExpression, span): typeSwitchExpression(subject, cases,
				defaultExpression, span, scope, expectedType);
			case ObjectLiteral(fields, span): typeObjectLiteral(fields, span, scope, expectedType);
			case ArrayLiteral(values, span): typeArrayLiteral(values, span, scope, expectedType);
			case MapLiteral(entries, span): typeMapLiteral(entries, span, scope, expectedType);
			case ArrayComprehension(keyName, valueName, iterable, predicate, value, flattened, span, keySpan,
				valueSpan):
				typeArrayComprehension(keyName, valueName, iterable, predicate, value, flattened, span, keySpan,
					valueSpan,
					scope, expectedType);
			case MapComprehension(keyName, valueName, iterable, predicate, key, value, span, keySpan, valueSpan):
				typeMapComprehension(keyName, valueName, iterable, predicate, key, value, span, keySpan, valueSpan,
					scope,
					expectedType);
			case Range(start, rangeEnd, span): typeRange(start, rangeEnd, span, scope);
			case NativeLayoutQuery(kind, type, field, span): typeNativeLayoutQuery(kind, type, field, span, scope);
			case KeyPathLiteral(root, fields, span): KeyPathTyping.literal(session, root, fields, span);
			case NewGeneric(typeName, typeArguments, arguments, span):
				var constructed = callResolver.typeConstruction(typeName, typeArguments, arguments, span, scope,
					expectedType, true);
				if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
					session.invalidateUnknownCall(scope);
				constructed;
			case New(typeName, arguments, span):
				var constructed = callResolver.typeConstruction(typeName, [], arguments, span, scope, expectedType,
					false);
				if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
					session.invalidateUnknownCall(scope);
				constructed;
			case NewArray(element, length, span): typeNewArray(element, length, span, scope);
			case NewMap(key, value, span): typeNewMap(key, value, span);
			case Index(array, offset, span): typeIndex(array, offset, span, scope);
			case Call(name, arguments, span, reference):
				var rawPointerCall = callResolver.typeRawPointerNullCall(name, arguments, span, expectedType);
				if (rawPointerCall != null)
					return rawPointerCall;
				if (name == "super")
					return callResolver.typeSuperCall(arguments, span, scope);
				var runtimeDataCall = callResolver.typeRuntimeDataCall(name, arguments, span, scope);
				if (runtimeDataCall != null)
					return runtimeDataCall;
				var builtinCall = callResolver.typeBuiltinCall(name, arguments, span, scope, expectedType);
				if (builtinCall != null)
					return builtinCall;
				callResolver.typeNamedCall(name, arguments, span, reference, scope, expectedType);
			case ClosureCall(callee, arguments, span): callResolver.typeClosureCall(callee, arguments, span, scope,
				null, true, expectedType);
			case GenericCall(written, typeArguments, span):
				callResolver.typeGenericCall(written, typeArguments, span, scope, expectedType);
			case MethodCall(object, name, arguments, span):
				var call = bodyTyper.typeMethodCall(object, name, arguments, span, scope, expectedType);
				if (!isPureCallExpression(call))
					scope.invalidateAllExpressions();
				call;
		};
		// A value whose type mentions a type variable a use has since filled reads as that type (`map.get(key) * 2`).
		if (session.monomorphs.active() && compiler.types.Monomorphs.contains(result.type))
			result = new TypedExpression(result.expression, compiler.types.Monomorphs.resolve(result.type),
				result.span, result.stableFlowValue, result.mapKeySource, result.storageType, result.semanticReference);
		session.enumRepresentations.discover(result.type);
		return result;
	}

	function typeNativeLayoutQuery(kind:compiler.syntax.Ast.NativeLayoutQueryKind, type:AstType, field:Null<String>,
			span:SourceSpan,
			scope:Scope):TypedExpression {
		var resolved = session.declarations.resolve(type, span, session.currentContext.typeSubstitutions);
		if (kind == TypeInfo)
			return typeNativeTypeInfo(resolved, span, scope);
		// A type parameter's layout is its representation's: the elaboration pass makes the query (`layoutQuery`).
		if (deferredLayout(resolved))
			return new TypedExpression(TParameterOperation(LayoutQuery(kind, resolved, field), []), TInt, span);
		return layoutQuery(kind, resolved, field, span);
	}

	/** `sizeof`, `alignof`, `offsetof` or `typeInfo` (`kind`) of `resolved`, which is no type parameter. */
	public function layoutQuery(kind:compiler.syntax.Ast.NativeLayoutQueryKind, resolved:CompilerType,
			field:Null<String>,
			span:SourceSpan):TypedExpression {
		if (kind == TypeInfo)
			return typeNativeTypeInfo(resolved, span, new Scope());
		var size:Int;
		var recordName:Null<String> = switch resolved {
			case TInstance(NominalKind.NativeValue, name, _): name.name;
			case TInstance(NominalKind.Class, name, _) if (isFlatStruct(name.name)): name.name;
			case _: null;
		};
		if (recordName != null)
			return typeRecordLayoutQuery(recordName, kind, field, span);
		if (kind == OffsetOf)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "offsetof requires a flat struct or native value record type", span);
		var hxiType = try NativeLayout.fieldType(resolved) catch (_:Dynamic) {
			fail(DiagnosticCode.NATIVE_OR_CATCH, 'Type "$resolved" has no fixed native ABI layout', span);
			cast null;
		}, layout = HxiAbi.forTarget(session.nativeAbiTarget).layout(hxiType);
		if (layout == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Type "$resolved" has no fixed native ABI layout for "${session.nativeAbiTarget}"', span);
		size = switch kind {
			case SizeOf: layout.size;
			case AlignOf: layout.align;
			case OffsetOf: 0;
			case TypeInfo: throw new InternalError("typeInfo was dispatched before scalar layout query handling");
		};
		return new TypedExpression(TIntLiteral(size), TInt, span);
	}

	/**
	 * Whether a layout query (`sizeof<T>()`, `alignof<T>()`, `offsetof`, `typeInfo<T>()`) is of a type parameter, whose layout is
	 * each specialization's: a body is typed with its type parameters as themselves only to be checked (a generic function or an
	 * abstract's member nothing calls) or for its signature, and no code comes from it, so the query gives a placeholder there
	 * and is checked in each specialization.
	 */
	public static function deferredLayout(type:CompilerType):Bool
		return type.match(TTypeParameter(_, _));

	function isFlatStruct(name:String):Bool {
		var declaration = session.classDecls.get(name);
		return declaration != null
			&& (declaration.isStruct == true || hasCRepresentation(declaration))
			&& StructProperties.satisfies(session.declarations,
			TInstance(NominalKind.Class, DeclarationId.of(name), []),
			StructProperties.FLAT_TYPE_NAME);
	}

	static function hasCRepresentation(declaration:compiler.syntax.Ast.AstClass):Bool {
		for (metadata in declaration.metadata)
			if (metadata.name == "repr" && metadata.arguments.length == 1)
				switch metadata.arguments[0] {
					case compiler.syntax.Ast.AstExpression.StringLiteral("C", _):
						return true;
					case _:
				}
		return false;
	}

	function typeRecordLayoutQuery(name:String, kind:compiler.syntax.Ast.NativeLayoutQueryKind, field:Null<String>,
			span:SourceSpan):TypedExpression {
		var layout = session.nativeLayoutsByName.get(name);
		if (layout == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'Record "$name" has no layout for ABI target "${session.nativeAbiTarget}"', span);
		var size = switch kind {
			case SizeOf: layout.size;
			case AlignOf: layout.alignment;
			case OffsetOf:
				if (field == null)
					fail(DiagnosticCode.NATIVE_OR_CATCH, "offsetof requires a field name", span);
				var found:Null<Int> = null;
				for (candidate in layout.fields)
					if (candidate.name == field)
						found = candidate.offset;
				if (found == null)
					fail(DiagnosticCode.NATIVE_OR_CATCH, 'Record "$name" has no field "$field"', span);
				cast found;
			case TypeInfo: throw new InternalError("typeInfo was dispatched before scalar layout query handling");
		};
		return new TypedExpression(TIntLiteral(size), TInt, span);
	}

	/** The type of `typeInfo<T>()`'s value, a `haxeon.TypeInfo` descriptor. */
	static function typeInfoType():CompilerType {
		var annotationArgumentType:CompilerType = TAnonymous("$haxeon.TypeInfoAnnotationArgument.v3", [
			{
				name: "name",
				type: TString,
				optional: false,
				isFinal: true
			},
			{
				name: "type",
				type: TString,
				optional: false,
				isFinal: true
			},
			{
				name: "value",
				type: TDynamic,
				optional: false,
				isFinal: true
			}
		]),
			annotationType:CompilerType = TAnonymous("$haxeon.TypeInfoAnnotation.v3",
				[
					{
						name: "name",
						type: TString,
						optional: false,
						isFinal: true
					},
					{
						name: "arguments",
						type: TArray(annotationArgumentType),
						optional: false,
						isFinal: true
					}
				]),
			nodeFields:Array<AnonymousField> = [],
			nodeType:CompilerType = TAnonymous("$haxeon.TypeInfoNode.v4", nodeFields),
			defaultType:CompilerType = TAnonymous("$haxeon.TypeInfoDefault.v1", [
				{
					name: "type",
					type: TString,
					optional: false,
					isFinal: true
				},
				{
					name: "value",
					type: TDynamic,
					optional: false,
					isFinal: true
				}
			]);
		nodeFields.push({
			name: "name",
			type: TString,
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "type",
			type: TString,
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "flat",
			type: TBool,
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "portable",
			type: TBool,
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "size",
			type: TNullable(TInt),
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "alignment",
			type: TNullable(TInt),
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "offset",
			type: TNullable(TInt),
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "defaultValue",
			type: TNullable(defaultType),
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "annotations",
			type: TArray(TString),
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "annotationValues",
			type: TArray(annotationType),
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "fields",
			type: TArray(nodeType),
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "arguments",
			type: TArray(nodeType),
			optional: false,
			isFinal: true
		});
		nodeFields.push({
			name: "recursive",
			type: TBool,
			optional: false,
			isFinal: true
		});
		var descriptorSizeType:CompilerType = TNullable(TInt),
			descriptorAlignmentType:CompilerType = TNullable(TInt),
			descriptorFields:Array<AnonymousField> = [
				{
					name: "version",
					type: TInt,
					optional: false,
					isFinal: true
				},
				{
					name: "name",
					type: TString,
					optional: false,
					isFinal: true
				},
				{
					name: "type",
					type: TString,
					optional: false,
					isFinal: true
				},
				{
					name: "sourceKind",
					type: TString,
					optional: false,
					isFinal: true
				},
				{
					name: "interfaces",
					type: TArray(TString),
					optional: false,
					isFinal: true
				},
				{
					name: "flat",
					type: TBool,
					optional: false,
					isFinal: true
				},
				{
					name: "portable",
					type: TBool,
					optional: false,
					isFinal: true
				},
				{
					name: "size",
					type: descriptorSizeType,
					optional: false,
					isFinal: true
				},
				{
					name: "alignment",
					type: descriptorAlignmentType,
					optional: false,
					isFinal: true
				},
				{
					name: "annotations",
					type: TArray(TString),
					optional: false,
					isFinal: true
				},
				{
					name: "annotationValues",
					type: TArray(annotationType),
					optional: false,
					isFinal: true
				},
				{
					name: "fields",
					type: TArray(nodeType),
					optional: false,
					isFinal: true
				},
				{
					name: "arguments",
					type: TArray(nodeType),
					optional: false,
					isFinal: true
				},
				{
					name: "hash",
					type: TString,
					optional: false,
					isFinal: true
				}
			];
		return TAnonymous("$haxeon.TypeInfo.v4", descriptorFields);
	}

	function typeNativeTypeInfo(resolved:CompilerType, span:SourceSpan, scope:Scope):TypedExpression {
		// A type parameter's descriptor is its representation's: the elaboration pass makes it (`layoutQuery`).
		if (deferredLayout(resolved))
			return new TypedExpression(TParameterOperation(LayoutQuery(TypeInfo, resolved, null), []), typeInfoType(),
				span);
		var name = descriptorRecordName(resolved);
		if (name == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH,
				'typeInfo requires a struct or legacy C value record, got "${SemanticSignature.display(resolved)}"',
				span);
		var descriptor = buildNativeTypeDescriptor(resolved);
		if (descriptor == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH, 'Value "$name" has no source declaration for typeInfo', span);
		var descriptorType = typeInfoType(),
			descriptorExpression = ObjectLiteral([
				objectField("version", IntegerLiteral(descriptor.version, span), span),
				objectField("name", StringLiteral(descriptor.name, span), span),
				objectField("type", StringLiteral(descriptor.type, span), span),
				objectField("sourceKind", StringLiteral(descriptor.sourceKind, span), span),
				objectField("interfaces", stringArray(descriptor.interfaces, span), span),
				objectField("flat", BoolLiteral(descriptor.flat, span), span),
				objectField("portable", BoolLiteral(descriptor.portable, span), span),
				objectField("size", nullableInteger(descriptor.size, span), span),
				objectField("alignment", nullableInteger(descriptor.alignment, span), span),
				objectField("annotations", stringArray(descriptor.annotations, span), span),
				objectField("annotationValues", annotationValuesExpression(descriptor.annotationValues, span), span),
				objectField("fields", ArrayLiteral([for (field in descriptor.fields) descriptorFieldExpression(field,
					span)], span), span),
				objectField("arguments", ArrayLiteral([for (argument in descriptor.arguments)
					descriptorFieldExpression(argument, span)], span), span),
				objectField("hash", StringLiteral(descriptor.hash, span), span)
			], span);
		return bodyTyper.typeExpression(descriptorExpression, scope, descriptorType);
	}

	/** Descriptors for every source struct and legacy C record in this typed program. */
	public function nativeTypeDescriptors():Array<NativeTypeDescriptorData> {
		// A generic struct has no native layout to describe: its type parameters' fields hold references.
		var names = [
			for (name in session.classDecls.withoutReads().keys())
				if (isStructDeclaration(session.classDecls.get(name))
				&& session.classDecls.get(name).typeParameters.length == 0) name
		];
		names.sort(Reflect.compare);
		var descriptors:Array<NativeTypeDescriptorData> = [];
		for (name in names) {
			var declaration = session.classDecls.get(name),
				kind = hasCRepresentation(declaration) ? NominalKind.NativeValue : NominalKind.Class,
				descriptor = buildNativeTypeDescriptor(TInstance(kind, DeclarationId.of(name), []));
			if (descriptor != null)
				descriptors.push(descriptor);
		}
		return descriptors;
	}

	/** Type-checks declared annotations on struct declarations and stored fields and records their constant values. */
	public function prepareNativeTypeAnnotations(program:AstProgram):Void {
		typedAnnotationValues = [];
		var structSchemas:Map<String, AstClass> = [],
			abstractSchemas:Map<String, AstAbstract> = [];
		for (declaration in program.classes)
			if (hasMetadata(declaration.metadata, "annotation")) {
				validateAnnotationMarker(declaration.metadata);
				if (declaration.isStruct != true)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, '@:annotation requires a value struct declaration',
						declaration.span);
				if (declaration.methods.length != 0)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation struct "${declaration.name}" cannot declare methods', declaration.span);
				for (field in declaration.fields)
					if (field.isStatic || field.type == null)
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Annotation struct "${declaration.name}" requires explicitly typed instance fields',
							field.span);
				if (abstractSchemas.exists(declaration.name))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Duplicate annotation declaration "${declaration.name}"',
						declaration.span);
				structSchemas.set(declaration.name, declaration);
			}
		for (declaration in program.abstracts)
			if (declaration.values != null && hasMetadata(declaration.metadata, "annotation")) {
				if (structSchemas.exists(declaration.name))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Duplicate annotation declaration "${declaration.name}"',
						declaration.span);
				validateAnnotationMarker(declaration.metadata);
				var underlying = session.declarations.resolve(declaration.underlying, declaration.span);
				if (!isAnnotationScalar(underlying))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation enum abstract "${declaration.name}" must use a supported scalar representation',
						declaration.span);
				abstractSchemas.set(declaration.name, declaration);
			}

		var annotationNames:Map<String, Bool> = [];
		for (name in structSchemas.keys())
			annotationNames.set(name, true);
		for (name in abstractSchemas.keys())
			annotationNames.set(name, true);
		for (name in structSchemas.keys()) {
			var schema = structSchemas.get(name);
			for (field in schema.fields) {
				var expected = session.declarations.resolve(field.type, field.span);
				if (!isAnnotationScalar(expected))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation field "${name}.${field.name}" must use a supported scalar type',
						field.span);
				if (field.initializer != null)
					typeAnnotationArgument(field.name, expected, field.initializer, {
						name: name,
						arguments: [],
						span: field.span
					});
			}
		}

		for (declaration in program.classes)
			if (isStructDeclaration(session.classDecls.get(declaration.name))) {
				typeAnnotationUses(declaration.metadata, declaration.name, annotationNames, structSchemas,
					abstractSchemas);
				for (field in declaration.fields)
					if (!field.isStatic)
						typeAnnotationUses(field.metadata, declaration.name + "." + field.name, annotationNames,
							structSchemas, abstractSchemas);
			}
	}

	function typeAnnotationUses(metadata:Array<AstMetadata>, owner:String, annotationNames:Map<String, Bool>,
			structSchemas:Map<String, AstClass>,
			abstractSchemas:Map<String, AstAbstract>):Void {
		var seen:Map<String, Bool> = [];
		for (annotation in metadata) {
			if (annotation.name == "annotation" || isBuiltInMetadata(annotation.name))
				continue;
			if (!annotationNames.exists(annotation.name))
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Unknown annotation "${annotation.name}" on "$owner"',
					annotation.span);
			if (seen.exists(annotation.name))
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Annotation "${annotation.name}" is repeated on "$owner"',
					annotation.span);
			seen.set(annotation.name, true);
			var arguments:Array<NativeTypeAnnotationArgument> = [];
			if (structSchemas.exists(annotation.name)) {
				var schema = structSchemas.get(annotation.name),
					fields = [for (field in schema.fields) if (!field.isStatic) field],
					fieldsByName:Map<String, AstField> = [for (field in fields) field.name => field],
					argumentsByName:Map<String, AstExpression> = [],
					namedSeen = false,
					positionalCount = 0;
				for (argument in annotation.arguments) {
					var named = namedAnnotationArgument(argument);
					if (named != null) {
						namedSeen = true;
						if (!fieldsByName.exists(named.name))
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Annotation "${annotation.name}" has unknown named argument "${named.name}"',
								named.span);
						if (argumentsByName.exists(named.name))
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Duplicate named argument "${named.name}" for annotation "${annotation.name}"',
								named.span);
						argumentsByName.set(named.name, named.value);
					} else {
						if (namedSeen)
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								"Positional annotation arguments cannot follow named arguments",
								annotation.span);
						if (positionalCount >= fields.length)
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Annotation "${annotation.name}" expects ${fields.length} arguments, got ${annotation.arguments.length}',
								annotation.span);
						argumentsByName.set(fields[positionalCount].name, argument);
						positionalCount++;
					}
				}
				for (index in 0...fields.length) {
					var field = fields[index],
						expected = session.declarations.resolve(field.type, field.span),
						expression = argumentsByName.get(field.name);
					if (expression == null)
						expression = field.initializer;
					if (expression == null) {
						if (!namedSeen && annotation.arguments.length < fields.length)
							fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
								'Annotation "${annotation.name}" expects ${fields.length} arguments, got ${annotation.arguments.length}',
								annotation.span);
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Annotation "${annotation.name}" is missing required argument "${field.name}"',
							annotation.span);
					}
					arguments.push(typeAnnotationArgument(field.name, expected, expression, annotation));
				}
			} else {
				var schema = abstractSchemas.get(annotation.name);
				if (schema == null)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Unknown annotation "${annotation.name}" on "$owner"',
						annotation.span);
				var expected = session.declarations.resolve(schema.underlying, schema.span);
				if (annotation.arguments.length != 1)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation "${annotation.name}" expects one argument, got ${annotation.arguments.length}',
						annotation.span);
				var nominal = TAbstract(DeclarationId.of(schema.name), [], expected),
					typed = bodyTyper.coerce(bodyTyper.typeExpression(annotation.arguments[0], new Scope(), nominal),
						nominal, 'annotation argument "value"',
						DiagnosticCode.ANNOTATION_OR_SCHEMA);
				arguments.push({
					name: "value",
					type: SemanticSignature.type(expected),
					value: annotationConstant(typed, annotation)
				});
			}
			typedAnnotationValues.set(metadataKey(annotation), [{name: annotation.name, arguments: arguments}]);
		}
	}

	static function namedAnnotationArgument(expression:AstExpression):Null<{
		name:String,
		value:AstExpression,
		span:SourceSpan
	}> {
		return switch expression {
			case AssignmentValue(compiler.syntax.Ast.AstStatement.Assignment(assignedName, value, _), span): {
				name: assignedName,
				value: value,
				span: span
			};
			case _: null;
		};
	}

	function typeAnnotationArgument(name:String, expected:CompilerType, expression:AstExpression,
			annotation:AstMetadata):NativeTypeAnnotationArgument {
		var typed = bodyTyper.coerce(bodyTyper.typeExpression(expression, new Scope(), expected), expected,
			'annotation argument "$name"', DiagnosticCode.ANNOTATION_OR_SCHEMA),
			value = annotationConstant(typed, annotation);
		return {name: name, type: SemanticSignature.type(expected), value: value};
	}

	function annotationConstant(expression:TypedExpression, annotation:AstMetadata):NativeTypeAnnotationValue
		return switch expression.expression {
			case TIntLiteral(value): IntValue(value);
			case TFloatLiteral(value) if (Math.isFinite(value)): FloatValue(value);
			case TStringLiteral(value): StringValue(value);
			case TBoolLiteral(value): BoolValue(value);
			case TNullLiteral: NullValue;
			case TNullableWrap(value), TAbiCast(value),
				TParameterConversion(value, _): annotationConstant(value, annotation);
			case TNegate(value):
				switch value.expression {
					case TIntLiteral(integer): IntValue(-integer);
					case TFloatLiteral(number) if (Math.isFinite(number)): FloatValue(-number);
					case _: invalidAnnotationConstant(annotation);
				}
			case TIntToFloat(value):
				switch value.expression {
					case TIntLiteral(integer): FloatValue(integer);
					case _: invalidAnnotationConstant(annotation);
				}
			case TFloatToInt(value):
				switch value.expression {
					case TFloatLiteral(number): IntValue(Std.int(number));
					case _: invalidAnnotationConstant(annotation);
				}
			case _: invalidAnnotationConstant(annotation);
		};

	static function invalidAnnotationConstant(annotation:AstMetadata):NativeTypeAnnotationValue
		return throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
			"Annotation values must be compile-time scalar constants",
			annotation.span));

	function typedMetadata(metadata:Array<AstMetadata>):Array<NativeTypeAnnotationData> {
		var result:Array<NativeTypeAnnotationData> = [];
		for (annotation in metadata) {
			if (annotation.name == "renamedFrom") {
				if (annotation.arguments.length != 1)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "@:renamedFrom requires exactly one string literal",
						annotation.span);
				var oldName = switch annotation.arguments[0] {
					case StringLiteral(value, _): value;
					case _: throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						"@:renamedFrom requires exactly one string literal", annotation.span));
				};
				if (oldName.length == 0)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "@:renamedFrom cannot name an empty field",
						annotation.span);
				result.push({
					name: "renamedFrom",
					arguments: [{name: "value", type: "String", value: StringValue(oldName)}]
				});
				continue;
			}
			var values = typedAnnotationValues.get(metadataKey(annotation));
			if (values != null) {
				// The values were typed against the annotation's declaration (`prepareNativeTypeAnnotations`): using them reads it.
				var recorder = session.declarations.reads;
				if (recorder != null) {
					recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Members, annotation.name);
					var declaration = session.classDecls.entry(annotation.name);
					if (declaration != null)
						for (field in declaration.fields)
							if (field.initializer != null)
								recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Initializer,
									annotation.name + "." + field.name);
				}
				for (value in values)
					result.push(value);
			}
		}
		return result;
	}

	static function metadataKey(metadata:AstMetadata):String
		return metadata.span.file.path + ":" + metadata.span.start;

	static function hasMetadata(metadata:Array<AstMetadata>, name:String):Bool {
		for (annotation in metadata)
			if (annotation.name == name)
				return true;
		return false;
	}

	static function validateAnnotationMarker(metadata:Array<AstMetadata>):Void
		for (annotation in metadata)
			if (annotation.name == "annotation" && annotation.arguments.length != 0)
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "@:annotation does not accept arguments", annotation.span);

	static function isAnnotationScalar(type:CompilerType):Bool
		return switch type {
			case TInt | TFloat | TString | TBool: true;
			case TNullable(element): isAnnotationScalar(element);
			case TAbstract(_, _, representation): isAnnotationScalar(representation);
			case _: false;
		};

	static function isBuiltInMetadata(name:String):Bool
		return switch name {
			case "access" | "allow" | "annotation" | "arrayAccess" | "assertLayout" | "cNative" | "expose" | "flat"
				| "forward" | "from" | "hiddenUnless" | "hlNative" | "hlType" | "id" | "isVar" | "keep" | "nonBlocking"
				| "metadata"
				| "noCompletion" | "noInline" | "op" | "optional" | "portable" | "privateAccess" | "pure"
				| "renamedFrom" | "repr" | "value" | "wire": true;
			case _: false;
		};

	function buildNativeTypeDescriptor(resolved:CompilerType):Null<NativeTypeDescriptorData> {
		var name = descriptorRecordName(resolved);
		if (name == null)
			return null;
		var declaration = session.classDecls.get(name);
		if (declaration == null)
			return null;
		var root = descriptorNode(name, resolved, null, [for (metadata in declaration.metadata) metadata.name],
			typedMetadata(declaration.metadata), []),
			identity = SemanticSignature.type(resolved),
			sourceKind = descriptorSourceKind(declaration),
			interfaces = descriptorInterfaces(resolved);
		return {
			version: NativeTypeDescriptor.VERSION,
			name: root.name,
			type: root.type,
			sourceKind: sourceKind,
			interfaces: interfaces,
			flat: root.flat,
			portable: root.portable,
			size: root.size,
			alignment: root.alignment,
			annotations: root.annotations,
			annotationValues: root.annotationValues,
			fields: root.fields,
			arguments: root.arguments,
			hash: NativeTypeDescriptor.contentHash(identity, name, root.type, sourceKind, interfaces, root.flat,
				root.portable, root.size, root.alignment,
				root.annotations, root.annotationValues, root.fields, root.arguments)
		};
	}

	static function descriptorSourceKind(declaration:AstClass):String
		return if (declaration.isStruct == true) "struct" else if (hasCRepresentation(declaration)) "native-value"
			else "class";

	function descriptorInterfaces(type:CompilerType):Array<String> {
		var unique:Map<String, Bool> = [], values:Array<String> = [];
		for (interfaceType in session.declarations.inheritance.inheritedInterfaces(type)) {
			var identity = SemanticSignature.type(interfaceType);
			if (!unique.exists(identity)) {
				unique.set(identity, true);
				values.push(identity);
			}
		}
		values.sort(Reflect.compare);
		return values;
	}

	function descriptorNode(fieldName:String, type:CompilerType, offset:Null<Int>, annotations:Array<String>,
			annotationValues:Array<NativeTypeAnnotationData>, visiting:Array<String>,
			defaultValue:Null<NativeTypeDescriptorDefault> = null):NativeTypeDescriptorField {
		var name = descriptorRecordName(type),
			recursive = name != null && visiting.indexOf(name) >= 0,
			facts = StructProperties.evaluate(session.declarations, type),
			layout = facts.flat ? descriptorLayout(type) : null,
			// A generic struct is no native layout: described by its type and arguments, not its fields.
			generic = name != null && session.classDecls.get(name) != null
				&& session.classDecls.get(name).typeParameters.length > 0,
			nested = recursive || name == null || generic ? [] : descriptorFields(name, visiting),
			arguments = descriptorArguments(type, visiting);
		return {
			name: fieldName,
			type: SemanticSignature.type(type),
			flat: facts.flat,
			portable: facts.portable,
			size: layout == null ? null : layout.size,
			alignment: layout == null ? null : layout.alignment,
			offset: offset,
			defaultValue: defaultValue,
			annotations: annotations,
			annotationValues: annotationValues,
			fields: nested,
			arguments: arguments,
			recursive: recursive
		};
	}

	function descriptorFields(name:String, visiting:Array<String>):Array<NativeTypeDescriptorField> {
		var declaration = session.classDecls.get(name);
		if (declaration == null)
			return [];
		var layout = session.nativeLayoutsByName.get(name),
			offsets:Map<String, Int> = [];
		if (layout != null)
			for (field in layout.fields)
				offsets.set(field.name, field.offset);
		var nestedVisiting = visiting.concat([name]),
			fields:Array<NativeTypeDescriptorField> = [];
		for (field in declaration.fields)
			if (!field.isStatic && descriptorFieldHasStorage(field) && field.type != null) {
				var fieldType = session.declarations.resolve(field.type, field.span,
					session.currentContext.typeSubstitutions),
					fieldAnnotations = [for (metadata in field.metadata) metadata.name],
					defaultValue = descriptorDefaultValue(name, field.name, fieldType, field.initializer, field.span);
				fields.push(descriptorNode(field.name, fieldType, offsets.get(field.name), fieldAnnotations,
					typedMetadata(field.metadata), nestedVisiting,
					defaultValue));
			}
		return fields;
	}

	function descriptorDefaultValue(owner:String, fieldName:String, type:CompilerType, initializer:Null<AstExpression>,
			span:SourceSpan):Null<NativeTypeDescriptorDefault> {
		if (initializer == null)
			return null;
		// The descriptor holds the default: the unit asking for it reads the field's initializer.
		var recorder = session.declarations.reads;
		if (recorder != null)
			recorder.read(compiler.semantic.DeclarationFacts.FactAspect.Initializer, owner + "." + fieldName);
		var value = descriptorDefaultConstant(type, initializer);
		if (value == null) {
			var reason = switch initializer {
				case NullLiteral(_) if (!isNullableDefaultType(type))
					: "null requires an explicitly nullable field type";
				case _:
					var nativeInteger = switch type {
						case TNativeScalar(name): {name: name};
						case _: null;
					};
					var integer = integerDefaultLiteral(initializer);
					if (nativeInteger != null
						&& integer != null
						&& !NativeTypeDescriptor.integerDefaultFits('native-scalar:${nativeInteger.name}',
						integer)) 'integer literal $integer is outside the range of native scalar ${nativeInteger.name}'
					else "only scalar literal defaults are supported; executable and computed defaults are unsupported";
			};
			fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Native descriptor field "$owner.$fieldName" has an unsupported default: $reason', span);
		}
		var valueType = switch value {
			case IntValue(_): "Int";
			case FloatValue(_): "Float";
			case StringValue(_): "String";
			case BoolValue(_): "Bool";
			case NullValue: "Null";
		};
		return {type: valueType, value: value};
	}

	function descriptorDefaultConstant(type:CompilerType, initializer:AstExpression):Null<NativeTypeAnnotationValue>
		return switch type {
			case TNullable(element):
				switch initializer {
					case NullLiteral(_): NullValue;
					case _: descriptorDefaultConstant(element, initializer);
				};
			case TAbstract(_, _, representation): descriptorDefaultConstant(representation, initializer);
			case TNativeScalar("f32"):
				var value = floatDefaultLiteral(initializer);
				if (value == null) null;
				else {
					var rounded = NativeTypeDescriptor.float32DefaultValue(value);
					if (rounded == null)
						null
							else FloatValue(cast rounded);
				};
			case TNativeScalar(name): var integer = integerDefaultLiteral(initializer);
				integer == null || !NativeTypeDescriptor.integerDefaultFits('native-scalar:$name',
					integer) ? null : IntValue(integer);
			case TInt:
				switch initializer {
					case IntegerLiteral(value, _) | HexBitsLiteral(value, _): IntValue(value);
					case Negate(IntegerLiteral(value, _) | HexBitsLiteral(value, _), _): IntValue(-value);
					case _: null;
				};
			case TFloat: var value = floatDefaultLiteral(initializer);
				value == null || !Math.isFinite(value) ? null : FloatValue(value);
			case TString:
				switch initializer {
					case StringLiteral(value, _): StringValue(value);
					case _: null;
				};
			case TBool:
				switch initializer {
					case BoolLiteral(value, _): BoolValue(value);
					case _: null;
				};
			case _: null;
		};

	static function floatDefaultLiteral(initializer:AstExpression):Null<Float>
		return switch initializer {
			case IntegerLiteral(value, _) | HexBitsLiteral(value, _): value;
			case FloatLiteral(value, _): value;
			case Negate(IntegerLiteral(value, _) | HexBitsLiteral(value, _), _): -value;
			case Negate(FloatLiteral(value, _), _): -value;
			case _: null;
		};

	static function integerDefaultLiteral(initializer:AstExpression):Null<Int>
		return switch initializer {
			case IntegerLiteral(value, _) | HexBitsLiteral(value, _): value;
			case Negate(IntegerLiteral(value, _) | HexBitsLiteral(value, _), _): -value;
			case _: null;
		};

	static function isNullableDefaultType(type:CompilerType):Bool
		return switch type {
			case TNullable(_): true;
			case TAbstract(_, _, representation): isNullableDefaultType(representation);
			case _: false;
		};

	function descriptorArguments(type:CompilerType, visiting:Array<String>):Array<NativeTypeDescriptorField> {
		var arguments:Array<{name:String, type:CompilerType}> = switch type {
			case TNullable(element) | TArray(element) | TIterator(element): [{name: "element", type: element}];
			case TMap(key, value): [{name: "key", type: key}, {name: "value", type: value}];
			case TFunction(parameters, result, _):
				[for (index in 0...parameters.length)
					{
						name: 'parameter$index', type: parameters[index]
					}].concat([{
						name: "result",
						type: result
					}]);
			case TAbstract(_, parameters, representation):
				var values = [for (index in 0...parameters.length)
					{
						name: 'argument$index', type: parameters[index]
					}];
				if (parameters.length == 0 && SemanticSignature.type(representation) != SemanticSignature.type(type))
					values.push({name: "representation", type: representation});
				values;
			case TInstance(_, _, parameters): [for (index in 0...parameters.length)
				{
					name: 'argument$index', type: parameters[index]
				}];
			case _: [];
		};
		return [
			for (argument in arguments)
				descriptorNode(argument.name, argument.type, null, [], [], visiting)
		];
	}

	function descriptorLayout(type:CompilerType):Null<{size:Int, alignment:Int}> {
		var recordName = descriptorRecordName(type);
		if (recordName != null) {
			var record = session.nativeLayoutsByName.get(recordName);
			return record == null ? null : {size: record.size, alignment: record.alignment};
		}
		var nativeType:compiler.ffi.HxiModel.HxiType;
		try {
			nativeType = NativeLayout.fieldType(type);
		} catch (_:Dynamic) {
			return null;
		}
		var layout = HxiAbi.forTarget(session.nativeAbiTarget).layout(nativeType);
		return layout == null ? null : {size: layout.size, alignment: layout.align};
	}

	function descriptorRecordName(type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.NativeValue, name, _): name.name;
			case TInstance(NominalKind.Class, name,
				_) if (isStructDeclaration(session.classDecls.getById(name.symbol))): name.name;
			case TNullable(element): descriptorRecordName(element);
			case TAbstract(_, _, representation): descriptorRecordName(representation);
			case _: null;
		};

	static function isStructDeclaration(declaration:Null<compiler.syntax.Ast.AstClass>):Bool
		return declaration != null && (declaration.isStruct == true || hasCRepresentation(declaration));

	static function descriptorFieldHasStorage(field:compiler.syntax.Ast.AstField):Bool {
		if (descriptorHasDirectAccess(field.readAccess) || descriptorHasDirectAccess(field.writeAccess))
			return true;
		for (metadata in field.metadata)
			if (metadata.name == "isVar")
				return true;
		return false;
	}

	static function descriptorHasDirectAccess(access:Null<compiler.syntax.Ast.AstFieldAccess>):Bool
		return switch access {
			case compiler.syntax.Ast.AstFieldAccess.GetAccess | compiler.syntax.Ast.AstFieldAccess.SetAccess
				| compiler.syntax.Ast.AstFieldAccess.NeverAccess: false;
			case _: true;
		};

	static function nullableInteger(value:Null<Int>, span:SourceSpan):AstExpression
		return value == null ? NullLiteral(span) : IntegerLiteral(cast value, span);

	static function stringArray(values:Array<String>, span:SourceSpan):AstExpression
		return ArrayLiteral([for (value in values) StringLiteral(value, span)], span);

	static function descriptorFieldExpression(field:NativeTypeDescriptorField, span:SourceSpan):AstExpression
		return ObjectLiteral([
			objectField("name", StringLiteral(field.name, span), span),
			objectField("type", StringLiteral(field.type, span), span),
			objectField("flat", BoolLiteral(field.flat, span), span),
			objectField("portable", BoolLiteral(field.portable, span), span),
			objectField("size", nullableInteger(field.size, span), span),
			objectField("alignment", nullableInteger(field.alignment, span), span),
			objectField("offset", nullableInteger(field.offset, span), span),
			objectField("defaultValue", descriptorDefaultExpression(field.defaultValue, span), span),
			objectField("annotations", stringArray(field.annotations, span), span),
			objectField("annotationValues", annotationValuesExpression(field.annotationValues, span), span),
			objectField("fields",
				ArrayLiteral([for (child in field.fields) descriptorFieldExpression(child, span)], span), span),
			objectField("arguments", ArrayLiteral([for (argument in field.arguments) descriptorFieldExpression(argument,
				span)], span), span),
			objectField("recursive", BoolLiteral(field.recursive, span), span)
		], span);

	static function descriptorDefaultExpression(value:Null<NativeTypeDescriptorDefault>, span:SourceSpan):AstExpression
		return if (value == null) NullLiteral(span) else ObjectLiteral([
			objectField("type", StringLiteral(value.type, span), span),
			objectField("value", annotationConstantExpression(value.value, span), span)
		], span);

	static function annotationValuesExpression(values:Array<NativeTypeAnnotationData>, span:SourceSpan):AstExpression
		return ArrayLiteral([
			for (annotation in values)
				ObjectLiteral([
					objectField("name", StringLiteral(annotation.name, span), span),
					objectField("arguments", ArrayLiteral([
						for (argument in annotation.arguments)
							ObjectLiteral([
								objectField("name", StringLiteral(argument.name, span), span),
								objectField("type", StringLiteral(argument.type, span), span),
								objectField("value", annotationConstantExpression(argument.value, span), span)
							], span)
					], span), span)
				], span)
		], span);

	static function annotationConstantExpression(value:NativeTypeAnnotationValue, span:SourceSpan):AstExpression
		return switch value {
			case IntValue(value): IntegerLiteral(value, span);
			case FloatValue(value): FloatLiteral(value, span);
			case StringValue(value): StringLiteral(value, span);
			case BoolValue(value): BoolLiteral(value, span);
			case NullValue: NullLiteral(span);
		};

	static function objectField(name:String, value:AstExpression, span:SourceSpan):AstObjectField
		return {name: name, value: value, span: span};

	public function typeObjectLiteral(fields:Array<AstObjectField>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var objectExpected = objectLiteralExpectation(expectedType),
			expectedFields = anonymousFields(objectExpected),
			seen:Map<String, Bool> = [],
			typedFields:Array<TypedObjectField> = [];
		for (field in fields) {
			if (seen.exists(field.name))
				fail(DiagnosticCode.DUPLICATE_PARAMETER_OR_FIELD, 'Duplicate object field "${field.name}"', field.span);
			seen.set(field.name, true);
			var expectedField = anonymousField(expectedFields, field.name);
			if (expectedFields != null && expectedField == null)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Unexpected object field "${field.name}"', field.span);
			// A field of a dynamic object is Dynamic, so its value is typed in a Dynamic context: `{items: []}` passed as
			// Dynamic holds an Array<Dynamic>, while a value that has a type of its own keeps it.
			var fieldExpected = expectedField != null ? expectedField.type : objectExpected == null
				&& isDynamicExpectation(expectedType) ? TDynamic : null;
			var value = bodyTyper.typeExpression(field.value, scope, fieldExpected);
			if (expectedField != null)
				value = bodyTyper.coerce(value, expectedField.type, 'object field "${field.name}"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING,
					Assignment(value.span));
			else if ((switch (value.type) {
				case TNull: true;
				default: false;
			}))
				value = bodyTyper.coerce(value, TDynamic, 'object field "${field.name}"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING);
			typedFields.push({name: field.name, value: value});
		}
		if (expectedFields != null)
			for (field in expectedFields)
				if (!field.optional && !seen.exists(field.name))
					fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Missing object field "${field.name}"', span);
		// A literal is an open dynamic object where its fields are dynamic: passed as Dynamic, or empty with no structure
		// expected, where it has no field to lay out and gains its fields through reflection.
		var resolvedResult:CompilerType,
			isDynamic = objectExpected == null && (isDynamicExpectation(expectedType) || typedFields.length == 0);
		if (objectExpected == null) {
			var inferred:Array<AnonymousField> = [for (field in typedFields)
				{
					name: field.name,
					type: field.value.type,
					optional: false,
					isFinal: false
				}];
			inferred.sort((left, right) -> Reflect.compare(left.name, right.name));
			// Without an expected structure, the literal's structure stays open while its unit is typed, gaining the optional fields of
			// the structures it meets; it is named and registered when it closes (MonomorphFrames).
			var open = isDynamic ? null : session.monomorphs.openStructure(inferred, span);
			resolvedResult = if (open != null) open;
			else if (isDynamic && mentionsOpenField(inferred)) {
				// A dynamic object holding a literal's open structure has no record to name: its fields are dynamic.
				TDynamic;
			} else TAnonymous(anonymousTypeName(inferred), inferred);
		} else
			resolvedResult = objectExpected;
		var typeName = switch resolvedResult {
			case TAnonymous(name, _): name;
			default: "";
		};
		// Targets without native dynamic objects (Wasm) allocate the stdlib's dynamic object class.
		if (isDynamic)
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OBJECT);
		anonymousTypeRegistry.register(resolvedResult);
		return new TypedExpression(TObjectLiteral(typeName, typedFields, isDynamic),
			isDynamic ? TDynamic : resolvedResult, span);
	}

	function mentionsOpenField(fields:Array<AnonymousField>):Bool {
		for (field in fields)
			if (session.monomorphs.mentionsOpen(field.type))
				return true;
		return false;
	}

	static function isDynamicExpectation(type:Null<CompilerType>):Bool
		return switch type {
			case TDynamic: true;
			case TNullable(element): isDynamicExpectation(element);
			default: false;
		};

	public function typeArrayLiteral(values:Array<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var expectedMap = mapExpectation(expectedType);
		if (values.length == 0 && expectedMap != null) {
			DeclaredConformance.requireMapRuntime(session, expectedMap.key, expectedMap.value, span);
			return new TypedExpression(TMapLiteral([]), CompilerTypes.map(expectedMap.key, expectedMap.value), span);
		}
		// In a Dynamic context the literal is an Array<Dynamic>, its elements typed as Dynamic, as Haxe types it: on HashLink
		// `var a:Dynamic = [1, 2]` holds Dynamic elements, so `a[4] = 5` leaves nulls and `a[0] = "x"` stores a String.
		var dynamicContext = isDynamicExpectation(expectedType);
		var expectedElement = dynamicContext ? null : arrayElementExpectation(expectedType);
		if (values.length == 0 && expectedElement == null) {
			// Its element type is a type variable, which the first use that fixes it fills (`Monomorphs`).
			if (!dynamicContext)
				expectedElement = session.monomorphs.create("the element type of this empty array", span);
			if (!dynamicContext && expectedElement == null)
				fail(DiagnosticCode.TYPE_CONSTRAINT, "Empty array literal requires an expected element type", span);
			if (expectedElement == null)
				expectedElement = TDynamic;
		}
		var typedValues:Array<TypedExpression> = [],
			elementType = dynamicContext ? TDynamic : expectedElement;
		for (value in values) {
			var typedValue = bodyTyper.typeExpression(value, scope, (switch (elementType) {
				case TNull: true;
				default: false;
			}) ? null : elementType);
			if (expectedElement == null && !dynamicContext) {
				var joined = elementType == null ? typedValue.type : commonConditionalType(elementType,
					typedValue.type);
				if (joined == null)
					fail(DiagnosticCode.TYPE_CONSTRAINT,
						"Array elements have incompatible types; use Array<Dynamic> for a mixed-type array",
						typedValue.span);
				elementType = joined;
			}
			typedValues.push(typedValue);
		}
		if (elementType == null)
			throw new InternalError("Array element type was not resolved");
		// Elements that are all null (`[null]`) are a `Null<?>` whose `?` the first use that fixes it fills, as Haxe types them.
		if (elementType.match(TNull) && !dynamicContext) {
			var variable = session.monomorphs.create("the element type of this array of nulls", span);
			if (variable != null)
				elementType = TNullable(variable);
		}
		// Decide storage before coercing any element: a later Float or nullable value can widen it.
		typedValues = [
			for (value in typedValues)
				bodyTyper.coerce(value, elementType, "array element", DiagnosticCode.TYPE_CONSTRAINT, ArrayItem)
		];
		return new TypedExpression(TArrayLiteral(typedValues), CompilerTypes.array(elementType), span);
	}

	public function typeMapLiteral(entries:Array<AstMapEntry>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var expected = mapExpectation(expectedType),
			keyType = expected == null ? null : expected.key,
			valueType = expected == null ? null : expected.value,
			typedEntries:Array<TypedMapEntry> = [];
		for (entry in entries) {
			var key = bodyTyper.typeExpression(entry.key, scope, keyType),
				value = bodyTyper.typeExpression(entry.value, scope, valueType),
				resolvedKey:CompilerType,
				resolvedValue:CompilerType;
			if (keyType == null) {
				resolvedKey = key.type;
				keyType = resolvedKey;
			} else
				resolvedKey = keyType;
			if (valueType == null) {
				resolvedValue = value.type;
				valueType = resolvedValue;
			} else
				resolvedValue = valueType;
			typedEntries.push({
				key: bodyTyper.coerce(key, resolvedKey, "map key", DiagnosticCode.TYPE_CONSTRAINT,
					ParameterOf("set", "k")),
				value: bodyTyper.coerce(value, resolvedValue, "map value", DiagnosticCode.TYPE_CONSTRAINT,
					ParameterOf("set", "v"))
			});
		}
		// With nothing expected, `new Map()` has type variables for its key and value, which the first use that fixes them
		// fills (`Monomorphs`). As in Haxe, which picks the map's implementation from them, they cannot be left to Dynamic.
		if (keyType == null && entries.length == 0)
			keyType = session.monomorphs.create("the key type of this empty map", span, true);
		if (valueType == null && entries.length == 0)
			valueType = session.monomorphs.create("the value type of this empty map", span, true);
		if (keyType == null || valueType == null)
			fail(DiagnosticCode.TYPE_CONSTRAINT, "An empty map literal requires an expected key and value type", span);
		DeclaredConformance.requireMapRuntime(session, keyType, valueType, span);
		return new TypedExpression(TMapLiteral(typedEntries), CompilerTypes.map(keyType, valueType), span);
	}

	/** `0...held.length`, the indices of the array a comprehension over `index => element` holds. */
	/** Whether the capture `field` of the lambda `scope` is in is kept in a cell, so it can be written. */
	public static function isCellCapture(scope:Scope, field:String):Bool {
		var binding = scope.captureBinding(field);
		return binding != null && scope.isCellCaptured(binding);
	}

	/** The id of the binding a comprehension defined for `name`, which it must have. */
	static function definedLocal(binding:Null<LocalBinding>, name:String):TypedLocal {
		if (binding == null)
			throw new InternalError('Missing binding for local "$name"');
		return binding.local;
	}

	static function indexRange(held:TemporaryLocal, span:SourceSpan):AstExpression
		return Range(IntegerLiteral(0, span), Member(TemporaryVariable(held, span), "length", span), span);

	/**
	 * `expression` evaluated with `element` bound to `held[index]`. A nested `for` is flattened into its parent, so the
	 * binding goes into each part of that inner comprehension rather than around it, which would hide it.
	 */
	static function bindElement(element:String, elementSpan:SourceSpan, held:TemporaryLocal, index:String,
			indexSpan:SourceSpan, expression:AstExpression, span:SourceSpan):AstExpression
		return bindAround([
			VarDeclaration(element, null,
				Index(TemporaryVariable(held, span), DeclaredVariable(index, indexSpan.start, span), span),
				span, elementSpan)
		], expression, span);

	static function bindOptional(element:String, elementSpan:SourceSpan, held:TemporaryLocal, index:String,
			indexSpan:SourceSpan, expression:Null<AstExpression>, span:SourceSpan):Null<AstExpression>
		return expression == null ? null : bindElement(element, elementSpan, held, index, indexSpan, expression, span);

	/** `expression` evaluated after `bindings`, which go into each part of a flattened inner comprehension (`bindElement`). */
	static function bindAround(bindings:Array<AstStatement>, expression:AstExpression, span:SourceSpan):AstExpression
		return switch expression {
			case ArrayComprehension(innerKey, innerValue, iterable, filter, value, true, innerSpan, innerKeySpan,
				innerValueSpan):
				ArrayComprehension(innerKey, innerValue, bindAround(bindings, iterable, span),
					filter == null ? null : bindAround(bindings, filter, span), bindAround(bindings, value, span), true,
					innerSpan, innerKeySpan, innerValueSpan);
			default:
				BlockExpression(bindings, expression, span);
		};

	/**
	 * A comprehension `for (key => value in iterable)` over anything but an array or a map, as a loop over its entries
	 * (`StatementTyper.keyValueSource`): `make` builds it from the entries' iterator, the loop variable and the bindings of `key`
	 * and `value` from each entry. Null for an array, a map or a range, which have their own key-value loops.
	 */
	function keyValueComprehension(keyName:String, keySpan:SourceSpan, valueName:String, valueSpan:SourceSpan,
			iterable:AstExpression, typedIterable:TypedExpression,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>,
			make:(AstExpression, String, Array<AstStatement>) -> AstExpression):Null<TypedExpression> {
		var type = typedIterable.type;
		if (!IterationProtocol.structuralIterator(type) && !type.match(TIterator(_)))
			return null;
		// The entry is the comprehension's own loop variable, which syntax names, so it is declared at the comprehension's
		// start, where no source name is written, and read there (`DeclaredVariable`).
		var held = session.temporary("__haxeon_key_value_iterator" + span.start),
			entry = "__haxeon_key_value_entry" + span.start,
			bindings:Array<AstStatement> = [
				VarDeclaration(keyName, null, Member(DeclaredVariable(entry, span.start, span), "key", span), span,
					keySpan),
				VarDeclaration(valueName, null, Member(DeclaredVariable(entry, span.start, span), "value", span), span,
					valueSpan)
			];
		return bodyTyper.typeExpression(BlockExpression([
			TemporaryDeclaration(held, null, StatementTyper.keyValueSource(session, iterable, typedIterable, span),
				span)
		], make(TemporaryVariable(held, span), entry, bindings), span), scope, expectedType);
	}

	public function typeArrayComprehension(keyName:String, valueName:Null<String>, iterable:AstExpression,
			predicate:Null<AstExpression>, value:AstExpression,
			flattened:Bool, span:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var declaredIterable = bodyTyper.typeExpression(iterable, scope),
			typedIterable = BodyTyper.unwrapNullable(declaredIterable);
		session.nullSafety.checkIterable(declaredIterable);
		var declared = IterationProtocol.declaredBy(session.declarations, typedIterable.type, valueName != null);
		if (declared != null) {
			var call = MethodCall(iterable, declared, [], span);
			return typeArrayComprehension(keyName, valueName, call, predicate, value, flattened, span, keySpan,
				valueSpan,
				scope, expectedType);
		}
		if (IterationProtocol.structuralIterator(typedIterable.type))
			IterationProtocol.invalidateEffects(session, scope);
		var forwardedArray = AbstractForwarding.arrayStorage(session, typedIterable.type, "iterator");
		if (forwardedArray != null)
			typedIterable = session.representation.boundaryCast(typedIterable, forwardedArray);
		var forwardedMap = AbstractForwarding.mapStorage(session, typedIterable.type,
			valueName == null ? "iterator" : "keyValueIterator");
		if (forwardedMap != null)
			typedIterable = session.representation.boundaryCast(typedIterable, forwardedMap);
		// Haxe iterates any class instance or structure through its `iterator()` method.
		if (valueName == null
			&& IterationProtocol.structuralIterator(typedIterable.type)
			&& IterationProtocol.method(session.declarations, typedIterable.type, "iterator") != null)
			typedIterable = BodyTyper.unwrapNullable(IterationProtocol.call(session, typedIterable, "iterator"));
		typedIterable = CallResolver.iterationParameterSource(typedIterable, scope);
		var originalIterable = typedIterable,
			walk = CallResolver.mapLoopSource(typedIterable, valueName),
			loopScope = new Scope(scope),
			keyType:Null<CompilerType> = null,
			bodyExpressions = predicate == null ? [value] : [predicate, value];
		LoopFlow.enterExpressions(session, scope, bodyExpressions, span, valueName == null ? [keyName] : [
			keyName,
			valueName
		]);
		if (valueName != null) {
			var entries = keyValueComprehension(keyName, keySpan, valueName,
				BindingWalker.valuePosition(valueSpan, span), iterable,
				typedIterable, span, scope, expectedType,
				(entries, entry, bindings) -> ArrayComprehension(entry, null, entries,
				predicate == null ? null : bindAround(bindings, predicate, span), bindAround(bindings, value, span),
				flattened, span, span, null));
			if (entries != null)
				return entries;
		}
		if (walk != null) switch walk.map.type {
			case TMap(key, mapValue):
				DeclaredConformance.requireMapRuntime(session, key, mapValue, span);
				keyType = walk.bindsKey ? key : mapValue;
			default: throw new InternalError("A map comprehension walks a map");
		} else switch typedIterable.type {
			case TArray(element):
				if (valueName != null) {
					// `[for (index => element in array) ...]` loops over the indices and binds each element.
					var held = session.temporary("__haxeon_array" + span.start);
					return bodyTyper.typeExpression(BlockExpression([TemporaryDeclaration(held, null, iterable, span)],
						ArrayComprehension(keyName, null, indexRange(held, span),
						bindOptional(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						predicate, span),
						bindElement(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						value, span),
						flattened, span, keySpan, null),
						span),
						scope, expectedType);
				}
				keyType = element;
			case TIterator(element):
				if (valueName != null)
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Key/value array comprehension requires a Map", span);
				keyType = element;
			case TRange:
				if (valueName != null)
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Key/value array comprehension requires a Map", span);
				keyType = TInt;
			default:
				keyType = valueName == null ? IterationProtocol.element(session.declarations, typedIterable.type,
					false) : null;
				if (keyType == null)
					fail(DiagnosticCode.INDEX_OR_ITERATION,
						"Array comprehension requires an iterable or an iterator with hasNext():Bool and next()", span);
		}
		if (keyType == null)
			throw new InternalError("Array comprehension item type was not resolved");
		var keyBinding = loopScope.define(keyName, keyType, keySpan), valueBinding:Null<LocalBinding> = null;
		if (valueName != null)
			switch originalIterable.type {
				case TMap(_, mapValue):
					valueBinding = loopScope.define(valueName, mapValue, BindingWalker.valuePosition(valueSpan, span));
				default:
			}
		var map = valueName == null ? CallResolver.mapKeyIteratorSource(originalIterable) : null;
		if (map == null)
			map = valueName == null ? FlowAnalysis.mapKeySource(originalIterable, scope) : null;
		if (valueName == null
			&& !AstScan.mayRemoveMapEntries([for (expression in bodyExpressions) Expression(expression, span)],
			keyName)) {
			if (map != null) {
				var key = new TypedExpression(TLocal(keyBinding.local), keyType, span),
					entry = FlowAnalysis.mapEntryPlace(map, key, scope.places, true);
				if (entry != null)
					switch map.type {
						case TMap(_, value):
							loopScope.refineExpression(entry, value,
								FlowAnalysis.entryFactsSurviveCalls(scope, map));
						default:
					}
			}
		}
		// The condition and value are a loop's body, whose `break` and `continue` are the comprehension's own.
		session.currentContext.loopDepth++;
		var typedCondition = predicate == null
			? null : boolValue(bodyTyper.typeExpression(predicate, loopScope, TBool), Condition("if"));
		if (typedCondition != null && (switch (typedCondition.type) {
			case TBool: false;
			default: true;
		}))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "Array comprehension condition must be Bool", span);
		// The value is only computed where the condition holds, so it sees what the condition proves.
		var valueScope = typedCondition == null ? loopScope : FlowAnalysis.narrowedScope(loopScope, typedCondition,
			true, session.isPureCall);
		// A flattened inner comprehension (`for (x in a) for (y in b) v`) builds the arrays whose items become this array's, so
		// it is typed to the same element type: an inner array of a subtype would be read back as the wider one.
		var expectedElement = arrayElementExpectation(expectedType),
			valueExpectation = expectedElement != null && (switch value {
				case ArrayComprehension(_, _, _, _, _, true, _, _, _): true;
				case _: false;
			}) ? CompilerTypes.array(expectedElement) : expectedElement,
				typedValue = bodyTyper.typeExpression(value, valueScope, valueExpectation),
				flattenedElement = switch typedValue.expression {
			case TArrayComprehension(_, _, _, _, _, true): bodyTyper.arrayElementType(typedValue.type, span);
			case _: switch value {
					case ArrayComprehension(_, _, _, _, _, true, _, _, _): bodyTyper.arrayElementType(typedValue.type,
						span);
					case _: null;
				}
		},
			elementType = expectedElement == null
			? (flattenedElement == null ? typedValue.type : flattenedElement) : expectedElement;
		session.currentContext.loopDepth--;
		// A comprehension of nulls is an array of `Null<?>`, as an array literal of nulls is.
		if (expectedElement == null && flattenedElement == null && typedValue.type.match(TNull)) {
			var variable = session.monomorphs.create("the element type of this array of nulls", span);
			if (variable != null)
				elementType = TNullable(variable);
		}
		if (flattenedElement == null)
			typedValue = bodyTyper.coerce(typedValue, elementType, "array comprehension value",
				DiagnosticCode.TYPE_CONSTRAINT, ArrayItem);
		if (IterationProtocol.structuralIterator(typedIterable.type)) {
			var resultType = CompilerTypes.array(elementType),
				resultName = new TypedLocal("$comprehension-result:" + span.start);
			var result = new TypedExpression(TLocal(resultName), resultType, span);
			var append:TypedStatement = TExpression(new TypedExpression(TCollectionCall(result, "push", [typedValue]),
				TInt, span), span);
			if (flattenedElement != null) {
				var inner = new TypedLocal("$comprehension-item:" + span.start);
				append = TForIn(inner, null, typedValue, [
					TExpression(new TypedExpression(TCollectionCall(result, "push",
						[new TypedExpression(TLocal(inner), elementType, span)]), TInt, span), span)
				], span);
			}
			return structuralComprehension(typedIterable, keyBinding.local, typedCondition, append,
				resultName,
				new TypedExpression(TArrayLiteral([]), resultType, span), result, span);
		}
		var valueLocal = valueName == null ? null : definedLocal(valueBinding, valueName);
		return new TypedExpression(walk == null ? TArrayComprehension(keyBinding.local, null, typedIterable,
			typedCondition, typedValue, flattened) : TArrayComprehension(walk.bindsKey ? keyBinding.local : null,
			walk.bindsKey ? valueLocal : keyBinding.local, walk.map, typedCondition, typedValue, flattened),
			CompilerTypes.array(elementType), span, false, map);
	}

	public function typeMapComprehension(keyName:String, valueName:Null<String>, iterable:AstExpression,
			predicate:Null<AstExpression>, key:AstExpression,
			value:AstExpression, span:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var declaredIterable = bodyTyper.typeExpression(iterable, scope),
			typedIterable = BodyTyper.unwrapNullable(declaredIterable);
		session.nullSafety.checkIterable(declaredIterable);
		var declared = IterationProtocol.declaredBy(session.declarations, typedIterable.type, valueName != null);
		if (declared != null) {
			var call = MethodCall(iterable, declared, [], span);
			return typeMapComprehension(keyName, valueName, call, predicate, key, value, span, keySpan, valueSpan,
				scope,
				expectedType);
		}
		if (IterationProtocol.structuralIterator(typedIterable.type))
			IterationProtocol.invalidateEffects(session, scope);
		var forwardedArray = AbstractForwarding.arrayStorage(session, typedIterable.type, "iterator");
		if (forwardedArray != null)
			typedIterable = session.representation.boundaryCast(typedIterable, forwardedArray);
		var forwardedMap = AbstractForwarding.mapStorage(session, typedIterable.type,
			valueName == null ? "iterator" : "keyValueIterator");
		if (forwardedMap != null)
			typedIterable = session.representation.boundaryCast(typedIterable, forwardedMap);
		if (valueName == null
			&& IterationProtocol.structuralIterator(typedIterable.type)
			&& IterationProtocol.method(session.declarations, typedIterable.type, "iterator") != null)
			typedIterable = BodyTyper.unwrapNullable(IterationProtocol.call(session, typedIterable, "iterator"));
		typedIterable = CallResolver.iterationParameterSource(typedIterable, scope);
		var originalIterable = typedIterable,
			walk = CallResolver.mapLoopSource(typedIterable, valueName),
			loopScope = new Scope(scope),
			itemType:Null<CompilerType> = null;
		LoopFlow.enterExpressions(session, scope, predicate == null ? [key, value] : [predicate, key, value], span,
			valueName == null ? [keyName] : [
				keyName,
				valueName
			]);
		if (valueName != null) {
			var entries = keyValueComprehension(keyName, keySpan, valueName,
				BindingWalker.valuePosition(valueSpan, span), iterable,
				typedIterable, span, scope, expectedType,
				(entries, entry, bindings) -> MapComprehension(entry, null, entries,
				predicate == null ? null : bindAround(bindings, predicate, span), bindAround(bindings, key, span),
				bindAround(bindings, value, span), span, span, null));
			if (entries != null)
				return entries;
		}
		if (walk != null) switch walk.map.type {
			case TMap(mapKey, mapValue):
				DeclaredConformance.requireMapRuntime(session, mapKey, mapValue, span);
				itemType = walk.bindsKey ? mapKey : mapValue;
			default: throw new InternalError("A map comprehension walks a map");
		} else switch typedIterable.type {
			case TArray(element):
				if (valueName != null) {
					var held = session.temporary("__haxeon_array" + span.start);
					return bodyTyper.typeExpression(BlockExpression([TemporaryDeclaration(held, null, iterable, span)],
						MapComprehension(keyName, null, indexRange(held, span),
						bindOptional(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						predicate, span),
						bindElement(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						key, span),
						bindElement(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						value, span), span,
						keySpan, null),
						span),
						scope, expectedType);
				}
				itemType = element;
			case TIterator(element):
				if (valueName != null)
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Key/value map comprehension requires a Map", span);
				itemType = element;
			case TRange:
				if (valueName != null)
					fail(DiagnosticCode.INDEX_OR_ITERATION, "Key/value map comprehension requires a Map", span);
				itemType = TInt;
			default:
				itemType = valueName == null ? IterationProtocol.element(session.declarations, typedIterable.type,
					false) : null;
				if (itemType == null)
					fail(DiagnosticCode.INDEX_OR_ITERATION,
						"Map comprehension requires an iterable or an iterator with hasNext():Bool and next()", span);
		}
		if (itemType == null)
			throw new InternalError("Map comprehension item type was not resolved");
		var keyBinding = loopScope.define(keyName, itemType, keySpan), valueBinding:Null<LocalBinding> = null;
		if (valueName != null)
			switch originalIterable.type {
				case TMap(_, mapValue):
					valueBinding = loopScope.define(valueName, mapValue, BindingWalker.valuePosition(valueSpan, span));
				default:
			}
		// The condition, key and value are a loop's body, whose `break` and `continue` are the comprehension's own.
		session.currentContext.loopDepth++;
		var typedCondition = predicate == null
			? null : boolValue(bodyTyper.typeExpression(predicate, loopScope, TBool), Condition("if"));
		if (typedCondition != null && (switch (typedCondition.type) {
			case TBool: false;
			default: true;
		}))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "Map comprehension condition must be Bool", span);
		// The entry is only computed where the condition holds, so it sees what the condition proves.
		var entryScope = typedCondition == null ? loopScope : FlowAnalysis.narrowedScope(loopScope, typedCondition,
			true, session.isPureCall);
		var expected = mapExpectation(expectedType),
			typedKey = bodyTyper.typeExpression(key, entryScope, expected == null ? null : expected.key),
			typedValue = bodyTyper.typeExpression(value, entryScope, expected == null ? null : expected.value),
			resultKey = expected == null ? typedKey.type : expected.key,
			resultValue = expected == null ? typedValue.type : expected.value;
		session.currentContext.loopDepth--;
		typedKey = bodyTyper.coerce(typedKey, resultKey, "map comprehension key", DiagnosticCode.TYPE_CONSTRAINT,
			ParameterOf("set", "k"));
		typedValue = bodyTyper.coerce(typedValue, resultValue, "map comprehension value",
			DiagnosticCode.TYPE_CONSTRAINT,
			ParameterOf("set", "v"));
		DeclaredConformance.requireMapRuntime(session, resultKey, resultValue, span);
		if (IterationProtocol.structuralIterator(typedIterable.type)) {
			var resultType = CompilerTypes.map(resultKey, resultValue),
				resultName = new TypedLocal("$comprehension-result:" + span.start);
			var result = new TypedExpression(TLocal(resultName), resultType, span);
			return structuralComprehension(typedIterable, keyBinding.local, typedCondition,
				TMapAssign(result, typedKey, typedValue, span),
				resultName, new TypedExpression(TMapLiteral([]), resultType, span), result, span);
		}
		var valueLocal = valueName == null ? null : definedLocal(valueBinding, valueName);
		return new TypedExpression(walk == null ? TMapComprehension(keyBinding.local, null, typedIterable,
			typedCondition,
			typedKey, typedValue) : TMapComprehension(walk.bindsKey ? keyBinding.local : null,
			walk.bindsKey ? valueLocal : keyBinding.local, walk.map, typedCondition, typedKey, typedValue),
			CompilerTypes.map(resultKey, resultValue), span);
	}

	function structuralComprehension(iterable:TypedExpression, item:TypedLocal, condition:Null<TypedExpression>,
			append:TypedStatement, resultName:TypedLocal,
			initial:TypedExpression, result:TypedExpression, span:SourceSpan):TypedExpression {
		var held = new TypedLocal("$comprehension-iterator:" + span.start);
		var receiver = new TypedExpression(TLocal(held), iterable.type, span);
		var body = [
			TVar(item, IterationProtocol.call(session, receiver, "next"), span),
			condition == null ? append : TIf(condition, [append], [], span)
		];
		return new TypedExpression(TBlockExpression([
			TVar(resultName, initial, span),
			TVar(held, iterable, span),
			TWhile(IterationProtocol.call(session, receiver, "hasNext"), body, span)
		], result), result.type, span);
	}

	public function typeRange(start:AstExpression, rangeEnd:AstExpression, span:SourceSpan,
			scope:Scope):TypedExpression {
		var typedStart = plain(bodyTyper.typeExpression(start, scope, TInt)),
			typedEnd = plain(bodyTyper.typeExpression(rangeEnd, scope, TInt));
		if ((switch (typedStart.type) {
			case TInt: false;
			default: true;
		}) || (switch (typedEnd.type) {
			case TInt: false;
			default: true;
		}))
			fail(DiagnosticCode.INDEX_OR_ITERATION, "Range bounds must be Int values", span);
		return new TypedExpression(TRange(typedStart, typedEnd), TRange, span);
	}

	public function typeIndex(array:AstExpression, offset:AstExpression, span:SourceSpan, scope:Scope):TypedExpression {
		var declaredArray = bodyTyper.typeExpression(array, scope);
		return typeIndexOnTyped(declaredArray, null, array, offset, span, scope);
	}

	function typeIndexOnTyped(declaredArray:TypedExpression, pretypedIndex:Null<TypedExpression>, array:AstExpression,
			offset:AstExpression, span:SourceSpan, scope:Scope):TypedExpression {
		var typedArray = BodyTyper.unwrapNullable(declaredArray);
		session.nullSafety.checkArrayAccess(declaredArray, span);
		var accessed = pretypedIndex == null ? bodyTyper.abstractIndexCall(typedArray, false, [offset], span, scope)
			: null;
		if (accessed != null)
			return accessed;
		var typedIndex = pretypedIndex != null ? pretypedIndex : bodyTyper.typeExpression(offset, scope);
		var forwardedArray = AbstractForwarding.arrayStorage(session, typedArray.type, null);
		if (forwardedArray != null)
			typedArray = session.representation.boundaryCast(typedArray, forwardedArray);
		var forwardedMap = AbstractForwarding.mapStorage(session, typedArray.type, null);
		if (forwardedMap != null)
			typedArray = session.representation.boundaryCast(typedArray, forwardedMap);
		return switch typedArray.type {
			case TDynamic:
				// `dynamicValue[i]`: read when the program runs, as Haxe/HL reads the array the value holds.
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OPS);
				new TypedExpression(TCall(StdlibNames.DYNAMIC_OPS_INDEX, [
					typedArray,
					bodyTyper.dynamicIndex(typedIndex)
				]),
					TDynamic, span);
			case TMap(key, value):
				DeclaredConformance.requireMapRuntime(session, key, value, span);
				var typedKey = bodyTyper.coerce(typedIndex, key, "map key", DiagnosticCode.ASSIGNMENT_OR_BINDING,
					ParameterOf("get", "k")),
					entry = FlowAnalysis.mapEntryPlace(typedArray, typedKey, scope.places, false),
					refined = entry == null ? null : scope.resolveExpression(entry);
				new TypedExpression(TMapGet(typedArray, typedKey),
					refined == null ? CallResolver.nullableMapValue(value) : refined, span);
			default: typedIndex = plain(typedIndex, Index(span));
				if ((switch typedIndex.type {
					// A Dynamic index (an untyped `cast`) unifies with Int, as in Haxe.
					case TNever | TDynamic: true;
					case TAbstract(_, _, _): session.relations.isAssignable(typedIndex.type, TInt);
					default: false;
				})) typedIndex = bodyTyper.coerce(typedIndex, TInt, "array index", DiagnosticCode.INDEX_OR_ITERATION);
				if ((switch (typedIndex.type) {
					case TInt: false;
					default: true;
				})) fail(DiagnosticCode.INDEX_OR_ITERATION, "Array index must be Int",
					typedIndex.span);
				var element = bodyTyper.arrayElementType(typedArray.type,
					span);
				var access = new TypedExpression(TIndex(typedArray, typedIndex), element, span),
					refined = scope.resolveAccess(access);
				refined == null || TypeRelations.equals(refined,
					element) ? access : new TypedExpression(TCast(access), refined, span);
		};
	}

	public function typeNewArray(element:AstType, length:AstExpression, span:SourceSpan, scope:Scope):TypedExpression {
		var typedLength = bodyTyper.typeExpression(length, scope);
		if ((switch (typedLength.type) {
			case TInt: false;
			default: true;
		}))
			fail(DiagnosticCode.INDEX_OR_ITERATION, "Array length must be Int", typedLength.span);
		var loweredElement = bodyTyper.lowerType(element, span);
		if (!typedLength.expression.match(TIntLiteral(0)))
			callResolver.checkNewArrayElements(loweredElement, span);
		return new TypedExpression(TNewArray(loweredElement, typedLength), CompilerTypes.array(loweredElement), span);
	}

	public function typeNewMap(key:AstType, value:AstType, span:SourceSpan):TypedExpression {
		var loweredKey = bodyTyper.lowerType(key, span),
			loweredValue = bodyTyper.lowerType(value, span);
		DeclaredConformance.requireMapRuntime(session, loweredKey, loweredValue, span);
		return new TypedExpression(TNewMap(loweredKey, loweredValue), CompilerTypes.map(loweredKey, loweredValue),
			span);
	}

	public function typeSwitchExpression(expression:AstExpression, cases:Array<AstSwitchExpressionCase>,
			defaultExpression:Null<AstExpression>,
			span:SourceSpan, scope:Scope, expectedType:Null<CompilerType>):TypedExpression {
		// Extractor cases match as nested switches (`ExtractorPatterns`).
		if (ExtractorPatterns.present(compiler.syntax.SwitchCases.expressionPatterns(cases))) {
			for (capture in ExtractorPatterns.captures(compiler.syntax.SwitchCases.expressionPatterns(cases)))
				bodyTyper.rejectMatchPatternVariable(capture);
			return bodyTyper.typeExpression(ExtractorPatterns.rewriteExpression(expression,
				compiler.syntax.SwitchCases.expressionPerPattern(cases), defaultExpression,
				span, session.currentContext.temporaries),
				scope, expectedType);
		}
		// Structure patterns match as the tuple switch of the fields they name (`StructurePatterns`).
		if (StructurePatterns.present(compiler.syntax.SwitchCases.expressionPatterns(cases))) {
			var rewrite = StructurePatterns.rewriteExpression(expression,
				compiler.syntax.SwitchCases.expressionPerPattern(cases), defaultExpression, span,
				session.currentContext.temporaries);
			var typed:TypedExpression;
			bodyTyper.enterStructureSwitch(span, rewrite.columns);
			try
				typed = bodyTyper.typeExpression(rewrite.rewritten, scope, expectedType)
			catch (error:haxe.Exception) {
				bodyTyper.leaveStructureSwitch();
				throw error;
			}
			bodyTyper.leaveStructureSwitch();
			return typed;
		}
		var tupleElements = TupleSwitch.subjectElements(expression),
			typedSubject = tupleElements == null ? bodyTyper.typeExpression(expression,
				scope) : TupleSwitch.typeSubject(bodyTyper, tupleElements, span, scope),
			tupleTypes = TupleSwitch.elementTypes(typedSubject),
			constantType = bodyTyper.switchConstantType(typedSubject.type);
		var wholeValue = false;
		if (tupleTypes == null && constantType == null && !isArraySwitchable(typedSubject.type)
			&& !BodyTyper.isEnum(typedSubject.type)) {
			if (!TupleSwitch.wholeValueCases(compiler.syntax.SwitchCases.expressionPatterns(cases)))
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Switch requires an Int, String, Bool, array, or enum value",
					typedSubject.span);
			// `_`, names and `null` match any value: as the tuple of that one value (`TupleSwitch.wholeValueCases`).
			typedSubject = TupleSwitch.wholeValue(typedSubject);
			wholeValue = true;
			tupleTypes = TupleSwitch.elementTypes(typedSubject);
			cases = [for (switchCase in cases)
				{
					patterns: [for (pattern in switchCase.patterns) TupleSwitch.wholeValuePattern(pattern)],
					guard: switchCase.guard,
					result: switchCase.result,
					span: switchCase.span
				}];
		}
		var typedCases:Array<TypedSwitchExpressionCase> = [],
			deferredCaseResults:Map<Int, {expression:AstExpression, scope:Scope}> = [],
			deferredDefault:Null<{expression:AstExpression, scope:Scope}> = null,
			seenCases:Map<String, Bool> = [],
			resultType = expectedType,
			defaultScope = new Scope(scope),
			typedDefault:Null<TypedExpression> = null;
		if (defaultExpression != null) {
			if (expectedType == null && isEmptyArrayLiteral(defaultExpression))
				deferredDefault = {expression: defaultExpression, scope: defaultScope};
			else
				typedDefault = bodyTyper.typeExpression(defaultExpression, defaultScope, expectedType);
		}
		var caseScopes:Array<Scope> = [];
		// A switch arm can need the inferred result type to resolve an enum constructor
		// (for example, `case A: SomeConstructor(...); default: value;`). Seed that
		// context from the fallback before typing the arms; the normal branch join below
		// still permits widening and nullable results.
		if (expectedType == null && typedDefault != null && (switch (typedDefault.type) {
			case TNever: false;
			default: true;
		}))
			resultType = typedDefault.type;
		// Arms give each other context as a conditional's branches do: a null literal gives none, and makes the others'
		// context nullable.
		var armsHoldNull = defaultExpression != null && containsNullLiteral(defaultExpression);
		for (switchCase in cases)
			armsHoldNull = armsHoldNull || containsNullLiteral(switchCase.result);
		var caseTyper = new SwitchCaseTyper(bodyTyper);
		for (switchCase in cases) {
			var caseScope = new Scope(scope),
				matches = caseTyper.typePatterns(switchCase.patterns, switchCase.span, typedSubject, tupleTypes,
					constantType, scope, caseScope, switchCase.guard != null, seenCases);
			var parsedGuard = switchCase.guard,
				typedGuard = parsedGuard == null
					? null : bodyTyper.coerce(bodyTyper.typeExpression(parsedGuard, caseScope), TBool, "switch guard",
					DiagnosticCode.TYPE_CONSTRAINT, Condition("if")),
				caseIndex = typedCases.length,
				typedResult:TypedExpression;
			if (typedGuard != null)
				caseScope = FlowAnalysis.narrowedScope(caseScope, typedGuard, true, session.isPureCall);
			caseScopes.push(caseScope);
			var armContext = expectedType == null ? siblingContext(resultType, armsHoldNull) : expectedType;
			if (armContext == null && isEmptyArrayLiteral(switchCase.result)) {
				deferredCaseResults.set(caseIndex, {expression: switchCase.result, scope: caseScope});
				typedResult = new TypedExpression(TUnreachable, TNever, switchCase.span);
			} else
				typedResult = bodyTyper.typeExpression(switchCase.result, caseScope, armContext);
			if (expectedType == null && (switch (typedResult.type) {
				case TNever: false;
				default: true;
			})) {
				var joined = resultType == null ? typedResult.type : commonConditionalType(resultType,
					typedResult.type);
				if (joined == null)
					fail(DiagnosticCode.TYPE_CONSTRAINT, "Switch branches must have matching types", switchCase.span);
				resultType = joined;
			}
			typedCases.push({
				arms: [for (match in matches) SwitchCaseTyper.arm(match, typedGuard)],
				result: typedResult
			});
		}
		if (typedDefault != null && expectedType == null && (switch (typedDefault.type) {
			case TNever: false;
			default: true;
		})) {
			var joined = resultType == null ? typedDefault.type : commonConditionalType(resultType, typedDefault.type);
			if (joined == null)
				fail(DiagnosticCode.TYPE_CONSTRAINT, "Switch branches must have matching types", span);
			resultType = joined;
		}
		if (resultType == null)
			fail(DiagnosticCode.TYPE_CONSTRAINT, "Switch expression has no result branches", span);
		typedCases = [for (index in 0...typedCases.length) {
			var switchCase = typedCases[index],
				deferred = deferredCaseResults.get(index),
				result = deferred == null ? switchCase.result : bodyTyper.typeExpression(deferred.expression,
					deferred.scope, resultType);
			{
				arms:switchCase.arms, result:branchResult(result, resultType, "switch branch")
			};
		}];
		if (deferredDefault != null)
			typedDefault = bodyTyper.typeExpression(deferredDefault.expression, deferredDefault.scope, resultType);
		if (typedDefault == null && !seenCases.exists("$catchall")) {
			typedDefault = exhaustiveEnumAbstractDefault(typedSubject.type, seenCases, span);
			// As over an enum, a nullable subject need not match null: a null its arms leave throws "Null access".
			var nullArm = typedDefault == null ? null : SwitchNullCoverage.nullAccessArm(typedSubject, seenCases, span);
			if (nullArm != null) {
				typedCases.push({
					arms: [nullArm],
					result: branchResult(new TypedExpression(TThrowExpression(SwitchNullCoverage.nullAccess(span)),
						TNever,
						span), resultType, "switch branch")
				});
				caseScopes.push(new Scope(scope));
			}
		}
		if (typedDefault != null)
			typedDefault = branchResult(typedDefault, resultType, "switch branch");
		if (tupleTypes != null) {
			var unmatched = typedDefault != null ? null : TupleSwitch.unmatched(session, bodyTyper, tupleTypes,
				[for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
			if (unmatched == null && typedDefault == null)
				unmatched = SwitchNullCoverage.tupleWitness(session, bodyTyper, tupleTypes,
					[for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
			if (unmatched != null)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					TupleSwitch.missingCases(unmatched, bodyTyper.structureSwitchColumns(span), wholeValue),
					span);
		} else if (typedDefault == null && !seenCases.exists("$catchall")) {
			// A switch over Bool covers `true` and `false`; one over Null<Bool> need not match null (it reads as false).
			if (isBoolSwitch(typedSubject.type)) {
				var missing = [for (value in ["true", "false"]) if (!seenCases.exists('bool:$value')) value];
				if (missing.length > 0)
					fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Bool switch is missing cases: ${missing.join(", ")}',
						span);
			} else if (!BodyTyper.isEnum(typedSubject.type))
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, "Switch expression requires a default branch", span);
		}
		if (BodyTyper.isEnum(typedSubject.type) && typedDefault == null && !seenCases.exists("$catchall")) {
			var resolvedEnumName = Std.string(BodyTyper.enumName(typedSubject.type)),
				missing:Array<String> = [],
				coverageCases:Array<TypedSwitchCoverageCase> =
					[for (switchCase in typedCases) for (arm in switchCase.arms)
					{
						constructorIndex: arm.constructorIndex,
						subjectBinding: arm.subjectBinding,
						isCatchAll: arm.isCatchAll,
						guard: arm.guard,
						predicates: arm.predicates
					}];
			if (session.enumDecls.exists(resolvedEnumName)) {
				var enumDecl = session.enumDecls.get(resolvedEnumName);
				for (index in 0...enumDecl.cases.length)
					if (!seenCases.exists('enum:$resolvedEnumName:$index')
						&& !bodyTyper.enumCaseCovered(typedSubject.type, index, coverageCases))
						missing.push(enumDecl.cases[index].name);
			}
			// As in Haxe, the subject itself need not match null (it fails with a null access); a nullable payload below it
			// must (SwitchNullCoverage).
			if (missing.length == 0) {
				var nullWitness = SwitchNullCoverage.witness(session, bodyTyper, typedSubject.type,
					[for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
				if (nullWitness != null)
					missing.push(nullWitness);
			}
			if (missing.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Enum switch is missing cases: ${missing.join(", ")}',
					span);
		}
		var paths = caseScopes.copy(),
			pathTypes = [for (switchCase in typedCases) switchCase.result.type];
		if (typedDefault != null) {
			paths.push(defaultScope);
			pathTypes.push(typedDefault.type);
		}
		scope.join(continuingPaths(paths, pathTypes));
		return new TypedExpression(TSwitchExpression(typedSubject, typedCases, typedDefault), resultType, span);
	}

	/** The branch scopes control can leave normally: those whose value is not Never (a throw, a return, a break). */
	static function continuingPaths(scopes:Array<Scope>, types:Array<CompilerType>):Array<Scope>
		return [for (index in 0...scopes.length)
			if (!(switch (types[index]) {
				case TNever: true;
				default: false;
			})) scopes[index]];

	static function isEmptyArrayLiteral(expression:AstExpression):Bool
		return switch expression {
			case ArrayLiteral(values, _): values.length == 0;
			default: false;
		};

	static function isArraySwitchable(type:CompilerType):Bool
		return switch type {
			case TArray(_): true;
			default: false;
		};

	static function isBoolSwitch(type:CompilerType):Bool
		return switch type {
			case TBool | TNullable(TBool): true;
			default: false;
		};

	public function typeConditional(predicate:AstExpression, whenTrue:AstExpression, whenFalse:AstExpression,
			span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		var typedCondition = boolValue(bodyTyper.typeExpression(predicate, scope, TBool), Condition("if"));
		if (!sameType(typedCondition.type, TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Conditional expression requires a Bool condition", span);
		var trueScope = FlowAnalysis.narrowedScope(scope, typedCondition, true, session.isPureCall),
			falseScope = FlowAnalysis.narrowedScope(scope, typedCondition, false, session.isPureCall),
			contextualType = expectedType;
		if (contextualType == null) {
			contextualType = bodyTyper.contextualExpressionType(whenTrue, trueScope);
			if (contextualType == null)
				contextualType = bodyTyper.contextualExpressionType(whenFalse, falseScope);
			if (contextualType != null
				&& !isNullable(contextualType)
				&& (switch (contextualType) {
					case TNull: false;
					default: true;
				})
					&& (containsNullLiteral(whenTrue) || containsNullLiteral(whenFalse)))
					contextualType = CompilerTypes.nullable(contextualType);
		}
		// An empty literal takes its type from the other branch, whichever side it is on.
		var earlyFalse:Null<TypedExpression> = null;
		if (contextualType == null && isEmptyLiteral(whenTrue)) {
			earlyFalse = bodyTyper.typeExpression(whenFalse, falseScope);
			if ((switch (earlyFalse.type) {
				case TNull: false;
				default: true;
			}) && (switch (earlyFalse.type) {
				case TNever: false;
				default: true;
			}))
				contextualType = earlyFalse.type;
		}
		var typedTrue = bodyTyper.typeExpression(whenTrue, trueScope, contextualType),
			branchExpected = expectedType == null && (switch (typedTrue.type) {
				case TNull: false;
				default: true;
			}) && (switch (typedTrue.type) {
			case TNever: false;
			default: true;
		}) ? (containsNullLiteral(whenFalse) ? CompilerTypes.nullable(typedTrue.type) : typedTrue.type) : expectedType,
			typedFalse = earlyFalse != null ? earlyFalse : bodyTyper.typeExpression(whenFalse, falseScope,
			branchExpected),
			resultType = expectedType == null ? commonConditionalType(typedTrue.type, typedFalse.type) : expectedType;
		if (resultType == null)
			fail(DiagnosticCode.TYPE_CONSTRAINT, "Conditional branches must have matching types", span);
		typedTrue = branchResult(typedTrue, resultType, "conditional branch");
		typedFalse = branchResult(typedFalse, resultType, "conditional branch");
		scope.join(continuingPaths([trueScope, falseScope], [typedTrue.type, typedFalse.type]));
		return new TypedExpression(TConditional(typedCondition, typedTrue, typedFalse), resultType, span);
	}

	/**
	 * The context the other branches' joined `type` gives a branch: none from a null literal, which has no type to give,
	 * and nullable when a branch holds a null literal.
	 */
	static function siblingContext(type:Null<CompilerType>, branchesHoldNull:Bool):Null<CompilerType> {
		if (type == null)
			return null;
		return switch type {
			case TNull | TNever: null;
			default: branchesHoldNull && !isNullable(type) ? CompilerTypes.nullable(type) : type;
		};
	}

	/** A branch in a Void context is evaluated for its effects and its value is discarded. */
	function branchResult(value:TypedExpression, resultType:CompilerType, context:String):TypedExpression {
		if ((switch (resultType) {
			case TVoid: false;
			default: true;
		}) || (switch (value.type) {
			case TVoid: true;
			default: false;
		}) || (switch (value.type) {
			case TNever: true;
			default: false;
		}))
			return bodyTyper.coerce(value, resultType, context, DiagnosticCode.TYPE_CONSTRAINT, Assignment(value.span));
		return new TypedExpression(TBlockExpression([TExpression(value, value.span)],
			new TypedExpression(TVoidLiteral, TVoid, value.span)), TVoid, value.span);
	}

	static function isEmptyLiteral(expression:AstExpression):Bool
		return switch expression {
			case ArrayLiteral(values, _): values.length == 0;
			case MapLiteral(entries, _): entries.length == 0;
			default: false;
		};

	public function typeCast(value:AstExpression, target:Null<AstType>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		// An untyped cast with nothing to take a type from (an element of `cast [for (x in xs) cast f(x)]`) is Dynamic: its
		// value goes wherever Dynamic goes, as Haxe's unknown type does there.
		var targetType = target == null ? (expectedType == null ? TDynamic : expectedType) : bodyTyper.lowerType(target,
			span);
		// An explicit type ascription guides its operand; an untyped cast separates source inference from its destination.
		// A cast to a sized integer narrows: its operand is typed on its own, so `cast(-1, UInt32)` is 0xFFFFFFFF.
		var typedValue = bodyTyper.typeExpression(value, scope,
			target == null || isSizedInteger(targetType) ? null : targetType);
		// An untyped cast takes whatever it is given, as Haxe's does; a typed one does not make a nullable value present.
		if (target != null)
			session.nullSafety.checkConversion(typedValue, targetType, Cast(span));
		// A value that never arrives (a `throw`) has every type, as Haxe's Never: `(throw e : Int)` and `cast (throw e)` are that
		// expression, typed as the target, as any other coercion of Never makes it.
		if (typedValue.type.match(TNever))
			return bodyTyper.coerce(typedValue, targetType, "cast", DiagnosticCode.TYPE_CONSTRAINT);
		// Lowering requires a typed null. Preserve nullable targets directly; use the normal Dynamic cast for scalars.
		if ((switch typedValue.type {
			case TNull: true;
			default: false;
		})) {
			if (session.relations.isAssignable(typedValue.type, targetType))
				return coerceCastNull(typedValue, targetType);
			typedValue = coerceCastNull(typedValue, TDynamic);
		}
		// Where a type parameter is on either side, what the cast makes depends on what the parameter stands for (a Dynamic
		// value cast to a structure keeps or copies the record): it is recorded, and the elaboration pass makes it.
		if (TypeRepresentation.mentionsTypeParameter(typedValue.type)
			|| TypeRepresentation.mentionsTypeParameter(targetType))
			return new TypedExpression(TParameterConversion(typedValue, Cast), targetType, span,
				typedValue.stableFlowValue);
		// A Float cast to a UInt32 or UInt64 truncates as unsigned: through the 64 bits that hold every such value.
		if (TypeRelations.isUnsignedInteger(targetType) && TypeRelations.integerKind(typedValue.type) == null
			&& (sameType(typedValue.type, TFloat) || typedValue.type.match(TNativeScalar("f32")))) {
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.FLOAT_METHODS);
			var bits = new TypedExpression(TCall(StdlibNames.FLOAT_TO_UNSIGNED_BITS, [
				bodyTyper.coerce(typedValue, TFloat, "cast", DiagnosticCode.TYPE_CONSTRAINT)
			]), TInt64, span);
			return new TypedExpression(TCast(bits), targetType, span);
		}
		return conversionResolver.adaptFunction(typedValue, targetType, span);
	}

	/**
	 * `(value : type)`, Haxe's type check: the value is typed with `type` expected (`([] : Array<Int>)`), must unify with it as an
	 * assignment does, converts implicitly (an Int to a Float, an abstract through its `@:to` or `@:from`), and the expression has
	 * `type`. Unlike `cast(value, type)` it never casts: `(base : Derived)` is an error.
	 */
	function typeCheckType(value:AstExpression, type:AstType, span:SourceSpan, scope:Scope):TypedExpression {
		var targetType = bodyTyper.lowerType(type, span),
			typedValue = bodyTyper.typeExpression(value, scope, targetType);
		return bodyTyper.coerce(typedValue, targetType, "type check", DiagnosticCode.TYPE_CONSTRAINT, Cast(span));
	}

	/** Give each null-producing arm a concrete type without discarding its evaluation. */
	function coerceCastNull(value:TypedExpression, expected:CompilerType):TypedExpression {
		return switch value.expression {
			case TBlockExpression(statements, result):
				new TypedExpression(TBlockExpression(statements, coerceCastNull(result, expected)), expected,
					value.span);
			case TConditional(condition, whenTrue, whenFalse):
				new TypedExpression(TConditional(condition, coerceCastNull(whenTrue, expected),
					coerceCastNull(whenFalse, expected)), expected, value.span);
			case TSwitchExpression(subject, cases, defaultExpression):
				var converted:Array<TypedSwitchExpressionCase> = [for (item in cases)
					{
						arms: item.arms, result: coerceCastNull(item.result, expected)
					}];
				new TypedExpression(TSwitchExpression(subject, converted,
					defaultExpression == null ? null : coerceCastNull(defaultExpression, expected)),
					expected, value.span);
			default: bodyTyper.coerce(value, expected, "cast", DiagnosticCode.TYPE_CONSTRAINT);
		};
	}

	/**
	 * An operator with a Dynamic operand: what the values are is only known when the program runs, so it calls
	 * `runtime.DynamicOps` with every operand boxed. Null unless an operand is Dynamic and the others are numbers or
	 * Dynamic as well (or Strings, for the ordering operators).
	 */
	function dynamicOperation(name:String, operands:Array<TypedExpression>, result:CompilerType, span:SourceSpan,
			orderable:Bool = false):Null<TypedExpression> {
		var dynamicOperand = false;
		for (operand in operands)
			if (sameType(operand.type, TDynamic))
				dynamicOperand = true;
			else if (!isNumeric(operand.type) && !(orderable && sameType(operand.type, TString)))
				return null;
		if (!dynamicOperand)
			return null;
		session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OPS);
		var boxed = [for (operand in operands) bodyTyper.coerce(operand, TDynamic, "dynamic operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION)];
		return new TypedExpression(TCall(StdlibNames.DYNAMIC_OPS + "." + name, boxed), result, span);
	}

	public function negate(value:AstExpression, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExpression {
		// A negative literal where a sized integer is expected is that integer, and must fit it: -128 is an Int8.
		switch expectedType {
			case TNullable(element = TNativeScalar(_)): expectedType = element;
			default:
		}
		if (expectedType != null && isSizedInteger(expectedType))
			switch value {
				case IntegerLiteral(number, _) | HexBitsLiteral(number, _):
					requireFits(-number, expectedType, span);
					return new TypedExpression(TIntLiteral(-number), expectedType, span);
				default:
			}
		var typedValue = bodyTyper.typeExpression(value, scope, (switch (expectedType) {
			case TInt64, TNativeScalar("f32"): true;
			default: false;
		}) ? expectedType : null);
		return negateTyped(typedValue, span, scope);
	}

	function negateTyped(typedValue:TypedExpression, span:SourceSpan, scope:Scope):TypedExpression {
		var overloaded = callResolver.typeAbstractOperator("u-", [typedValue], span, scope);
		if (overloaded != null)
			return overloaded;
		typedValue = plain(typedValue, UnaryOperand(span));
		var dynamicResult = dynamicOperation("neg", [typedValue], TFloat, span);
		if (dynamicResult != null)
			return dynamicResult;
		if (!isNumeric(typedValue.type))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				"Numeric negation requires an Int, Int64, Float or Float32 operand", span);
		return new TypedExpression(TNegate(typedValue), typedValue.type, span);
	}

	public function logicalNot(value:AstExpression, span:SourceSpan, scope:Scope):TypedExpression {
		var typedValue = boolValue(bodyTyper.typeExpression(value, scope), UnaryOperand(span));
		if (!sameType(typedValue.type, TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical negation requires a Bool operand", span);
		return new TypedExpression(TNot(typedValue), TBool, span);
	}

	/** See ConversionResolver.boolValue. */
	inline function boolValue(value:TypedExpression, ?use:NullSafetyUse):TypedExpression
		return ConversionResolver.boolValue(value, bodyTyper, use);

	/** See ConversionResolver.plainValue. */
	inline function plain(value:TypedExpression, ?use:NullSafetyUse):TypedExpression
		return ConversionResolver.plainValue(value, bodyTyper, use);

	public function throwExpression(value:AstExpression, span:SourceSpan, scope:Scope):TypedExpression
		return new TypedExpression(TThrowExpression(ThrownValue.of(session, bodyTyper,
			bodyTyper.typeExpression(value, scope), span)),
			TNever,
			span);

	/**
	 * `try value` with no `catch` (`Propagate`): the `Ok` value of the `Result` `value`, or, for an `Err`, a return of that
	 * error from the enclosing function, whose result is a `Result` with the same error type (`propagatedResult`). The value
	 * is held once and its case tested, so no name is looked up: a module's own `Ok` or `Result` cannot be picked instead.
	 */
	function propagate(value:AstExpression, span:SourceSpan, scope:Scope, ?expectedType:CompilerType):TypedExpression {
		var held = bodyTyper.typeExpression(value, scope, propagatedExpectation(expectedType, span)),
			heldType = compiler.types.Monomorphs.follow(held.type);
		var error = switch heldType {
			case TInstance(NominalKind.Enum, name, [_, error]) if (name == DeclarationId.RESULT): error;
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
					'"try" without "catch" takes a Result, got ${MissingMember.haxeType(held.type)}', span));
		};
		var resultType = propagatedResult(error, span), declaration = session.enumDecls.get(StdlibNames.RESULT);
		if (declaration == null)
			fail(DiagnosticCode.TYPE_CONSTRAINT, 'Cannot resolve enum "${StdlibNames.displayName(StdlibNames.RESULT)}"',
				span);
		var temporary = session.temporary("__haxeon_try" + span.start),
			binding = new Scope(scope).define(temporary.name, heldType, span, true, null, false, null,
				temporary);
		bodyTyper.bindCell(binding, heldType);
		var local = new TypedExpression(TLocal(binding.local), heldType, span),
			representation = session.representation;
		function payload(name:String):{index:Int, value:TypedExpression} {
			var index = 0;
			while (declaration.cases[index].name != name)
				index++;
			var parameter = declaration.cases[index].params[0],
				storage = representation.enumStorageType(declaration.typeParameters, parameter, heldType);
			return {
				index: index,
				value: representation.boundaryCast(new TypedExpression(TEnumField(local, index, 0), storage, span),
					representation.enumParameterType(declaration.typeParameters, parameter, heldType))
			};
		}
		var ok = payload("Ok"), err = payload("Err");
		var returned = new TypedExpression(TEnumConstruct(StdlibNames.RESULT, err.index, [
			representation.boundaryCast(err.value,
				representation.enumStorageType(declaration.typeParameters, declaration.cases[err.index].params[0],
				resultType))
		]), resultType, span),
			failed = new TypedExpression(TEqual(new TypedExpression(TEnumIndex(local), TInt, span),
				new TypedExpression(TIntLiteral(err.index), TInt, span)), TBool, span);
		return new TypedExpression(TBlockExpression([
			TVar(binding.local, held, span),
			TIf(failed, [TReturn(returned, span)], [], span)
		], ok.value), ok.value.type, span);
	}

	/**
	 * What a `try` expects its value to be when the `Ok` value is expected to be `expectedType`: a `Result` of it, with the
	 * function's error type, so a value that infers from its expected type does (`var config:Config = try decode(bytes)`).
	 */
	function propagatedExpectation(expectedType:Null<CompilerType>, span:SourceSpan):Null<CompilerType> {
		if (expectedType == null || VoidArguments.isVoid(expectedType) || !session.hasBody())
			return null;
		var context = session.currentContext, declared = context.expectedReturnType ?? context.inferredResult;
		var error = declared == null ? null : switch compiler.types.Monomorphs.follow(declared) {
			case TInstance(NominalKind.Enum, name, [_, error]) if (name == DeclarationId.RESULT): error;
			default: null;
		};
		if (error == null)
			error = session.monomorphs.create('the error of the Result that "try" takes', span);
		return error == null ? null : TInstance(NominalKind.Enum, DeclarationId.of(StdlibNames.RESULT), [
			expectedType,
			error
		]);
	}

	/**
	 * The result of the function a `try` is in, which returns its `Err`: a `Result` whose error type is `error`. An unannotated
	 * function's result, or an inferred lambda's, becomes one; a different error type is converted explicitly with `mapErr`.
	 */
	function propagatedResult(error:CompilerType, span:SourceSpan):CompilerType {
		if (!session.hasBody())
			fail(DiagnosticCode.TYPE_CONSTRAINT, '"try" without "catch" is only valid in a function', span);
		var context = session.currentContext,
			declared = context.expectedReturnType ?? context.inferredResult;
		if (declared == null || compiler.types.Monomorphs.isUnbound(declared)) {
			var value = session.monomorphs.create('the value of the Result that "try" returns', span);
			if (value == null)
				fail(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer the result of a function that uses "try"; declare it as a Result', span);
			var result = TInstance(NominalKind.Enum, DeclarationId.of(StdlibNames.RESULT), [value, error]);
			if (declared == null)
				context.inferredResult = result;
			else
				compiler.types.Monomorphs.close(declared, result);
			return result;
		}
		return switch compiler.types.Monomorphs.follow(declared) {
			case TInstance(NominalKind.Enum, name, [_, returned]) if (name == DeclarationId.RESULT):
				if (compiler.types.Monomorphs.isUnbound(returned))
					compiler.types.Monomorphs.unify(returned, error);
				else if (!TypeRelations.equals(compiler.types.Monomorphs.follow(returned),
					compiler.types.Monomorphs.follow(error)))
					fail(DiagnosticCode.TYPE_CONSTRAINT,
						'"try" passes on an error of type ${MissingMember.haxeType(error)}, but the function returns errors of type ${MissingMember.haxeType(returned)}; convert it with mapErr',
						span);
				declared;
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
					'"try" without "catch" returns its error from the function, which must return a Result, not ${MissingMember.haxeType(declared)}',
					span));
		};
	}

	/** `break` (`leaves`) or `continue` as an expression, which gives no value: as in Haxe, only inside a loop. */
	function loopJump(leaves:Bool, span:SourceSpan):TypedExpression {
		if (session.currentContext.loopDepth == 0)
			fail(DiagnosticCode.LOOP_CONTROL, '${leaves ? "break" : "continue"} is only valid inside a loop', span);
		return new TypedExpression(leaves ? TBreakExpression : TContinueExpression, TNever, span);
	}

	public function postfixIncrement(target:AstExpression, delta:Int, span:SourceSpan, scope:Scope):TypedExpression {
		// A static property is read and written through its accessors.
		if (isStaticProperty(target, scope))
			return rewrittenPostfixIncrement(target, delta, span, scope);
		var typedTarget = bodyTyper.typeExpression(target, scope);
		if (sameType(typedTarget.type, TDynamic) || isNullableNumber(storedType(target, typedTarget, scope)))
			return rewrittenPostfixIncrement(target, delta, span, scope);
		if (!sameType(typedTarget.type, TInt) && !sameType(typedTarget.type, TFloat)
			&& !typedTarget.type.match(TNativeScalar("f32"))
			&& !isSizedInteger(typedTarget.type))
			fail(DiagnosticCode.INCREMENT_TARGET, "Postfix increment requires a numeric target", span);
		var operation:TypedExpressionKind = switch typedTarget.expression {
			case TLocal(name): TPostfixLocal(name, delta);
			case TCaptured(name) if (isCellCapture(scope, name)): TPostfixCaptured(name, delta);
			case TStaticField(owner, name):
				PropertyWriteRules.rejectStaticMutation(session, owner, name, span);
				FinalFieldRules.rejectStaticMutation(session, owner, name, span);
				TPostfixStaticField(owner, name, delta);
			case TField(object, name):
				PropertyWriteRules.rejectInstanceMutation(session, object.type, name, span);
				switch object.type {
					case TAnonymous(_, fields):
						for (field in fields)
							if (field.name == name && field.isFinal)
								fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
									'Final anonymous field "$name" cannot be assigned', span);
					default:
				}
				FinalFieldRules.rejectInstanceMutation(session, object, name, span);
				ValuePlaceRules.requireWritable(session, object, span);
				scope.invalidateField(name);
				TPostfixField(object, name, delta);
			case TIndex(array, index): TPostfixIndex(array, index, delta);
			default:
				// An element an abstract reads and stores through `@:arrayAccess` methods.
				if (target.match(Index(_, _, _)))
					return rewrittenPostfixIncrement(target, delta, span, scope);
				// A property of an abstract or a class is read and written through its accessors.
				var property = switch target {
					case Member(object, field, _): {object: object, field: field};
					case Variable(name,
						variableSpan) if (name.indexOf(".") < 0 && bodyTyper.localAt(target, scope) == null
						&& scope.receiverType() != null):
						{object: Variable("this", variableSpan), field: name};
					case Variable(name, variableSpan) if (name.lastIndexOf(".") > 0):
						{
							object: Variable(name.substring(0, name.lastIndexOf(".")), variableSpan),
							field: name.substring(name.lastIndexOf(".") + 1)
						};
					default: null;
				};
				if (property != null && isAccessorProperty(property.object, property.field, scope))
					return rewrittenPostfixIncrement(Member(property.object, property.field, span), delta, span, scope,
						true);
				fail(DiagnosticCode.INCREMENT_TARGET, "Postfix increment target is not assignable", span);
				TPostfixLocal(new TypedLocal(""), delta);
		};
		switch target {
			case Variable(_, _):
				var local = bodyTyper.localAt(target, scope);
				if (local != null)
					scope.invalidateExpressionsForBinding(local);
			default:
		}
		return new TypedExpression(operation, typedTarget.type, span);
	}

	/**
	 * The type a place stores, not what flow narrowing has proved of its current value: after `count++` a `Null<Int>` local
	 * reads as an Int, but it still holds a `Null<Int>`.
	 */
	function storedType(target:AstExpression, typedTarget:TypedExpression, scope:Scope):CompilerType {
		switch target {
			case Variable(_, _):
				var local = bodyTyper.localAt(target, scope);
				if (local != null)
					return scope.declaredTypeOf(local);
			default:
		}
		return switch typedTarget.expression {
			case TField(object, name): session.representation.resolveField(object.type, name,
				typedTarget.span).semantic;
			default: typedTarget.type;
		};
	}

	/** A `Null<Int>` or `Null<Float>`, which `++` and `--` treat as the number, null as 0, as Haxe does. */
	public static function isNullableNumber(type:CompilerType):Bool
		return switch type {
			case TNullable(TInt | TFloat): true;
			default: false;
		};

	/** Whether `target` names a static property with an accessor (`ClassProperties`): `count`, `Counter.count`. */
	function isStaticProperty(target:AstExpression, scope:Scope):Bool {
		var place:Null<{owner:Null<String>, field:String}> = switch target {
			case Variable(name, _) if (name.indexOf(".") < 0):
				bodyTyper.localAt(target, scope) != null ? null : {
					owner: session.currentContext.lexicalOwner,
					field: name
				};
			case Variable(name, variableSpan):
				var dot = name.lastIndexOf(".");
				{
					owner:classReference(Variable(name.substring(0, dot), variableSpan), scope),
						field:name.substring(dot + 1)
				};
			case Member(object = Variable(_, _), field, _): {owner: classReference(object, scope), field: field};
			default: null;
		};
		if (place == null || place.owner == null)
			return false;
		var found = bodyTyper.findStaticFieldNullable(place.owner, place.field);
		return found != null && (ClassProperties.staticAccessor(session, found.owner, place.field, true) != null
			|| ClassProperties.staticAccessor(session, found.owner, place.field, false) != null);
	}

	/** The class `object` names (`Counter`, `pack.Counter`), or null when it names a value or nothing. */
	function classReference(object:AstExpression, scope:Scope):Null<String> {
		var mark = session.checkpoint();
		try
			return switch bodyTyper.typeReceiver(object, scope).expression {
				case TClassRef(className): className;
				default: null;
			}
				catch (_:CompileError) {
			session.rewind(mark);
			return null;
		}
	}

	/**
	 * Whether `object.field` names a property with accessors: of an abstract (`AbstractProperties`), of a class instance
	 * (`ClassProperties`) or of an interface, whose variables are reached through its methods (`InterfaceProperties`). `object`
	 * may name no value at all.
	 */
	function isAccessorProperty(object:AstExpression, field:String, scope:Scope):Bool {
		var mark = session.checkpoint();
		try {
			var type = BodyTyper.unwrapNullable(bodyTyper.typeReceiver(object, scope)).type;
			return AbstractProperties.find(session, type, field) != null
				|| InterfaceProperties.find(session, type, field) != null
				|| ClassProperties.hasInstanceAccessor(session, type, field);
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
	function rewrittenPostfixIncrement(target:AstExpression, delta:Int, span:SourceSpan, scope:Scope,
			stabilize:Bool = false):TypedExpression {
		var bindings:Array<AstStatement> = [];
		// An element's array and index are evaluated once, as for `values[i] += 1`.
		if (stabilize || target.match(Index(_, _, _))) {
			var stable = AssignmentTarget.stabilize(target, span, _ -> span, session.currentContext.temporaries);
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
		return bodyTyper.typeExpression(BlockExpression(statements, TemporaryVariable(old, span), span), scope);
	}

	public static function containsNullLiteral(expression:AstExpression):Bool
		return switch expression {
			case NullLiteral(_): true;
			case Conditional(_, whenTrue, whenFalse, _): containsNullLiteral(whenTrue)
				|| containsNullLiteral(whenFalse);
			default: false;
		};

	public function commonConditionalType(left:CompilerType, right:CompilerType):Null<CompilerType> {
		// Branches whose types still hold empty type variables share them, as Haxe unifies branch types:
		// `(flag ? flags : names).push(x)` fills both arrays' element from the one push.
		if (session.monomorphs.active()) {
			compiler.types.Monomorphs.unify(left, right);
			left = compiler.types.Monomorphs.resolve(left);
			right = compiler.types.Monomorphs.resolve(right);
		}
		if ((switch (left) {
			case TNever: true;
			default: false;
		}))
			return right;
		if ((switch (right) {
			case TNever: true;
			default: false;
		}) || sameType(left, right))
			return left;
		if (((switch (left) {
			case TInt: true;
			default: false;
		}) && (switch (right) {
			case TFloat: true;
			default: false;
		})) || ((switch (left) {
			case TFloat: true;
			default: false;
		}) && (switch (right) {
			case TInt: true;
			default: false;
		})))
			return TFloat;
		// Dynamic holds any value, so joining with it is Dynamic. Assignability alone would pick the other side, since
		// Dynamic converts to anything implicitly, and the Dynamic values would then need a cast that can fail.
		if ((switch (left) {
			case TDynamic: true;
			default: false;
		}) || (switch (right) {
			case TDynamic: true;
			default: false;
		}))
			return TDynamic;
		switch left {
			case TNull:
				return (switch (right) {
					case TVoid: true;
					default: false;
				}) ? null : (isNullable(right) ? right : CompilerTypes.nullable(right));
			case TNullable(inner) if (sameType(inner, right)):
				return left;
			default:
		}
		switch right {
			case TNull:
				return (switch (left) {
					case TVoid: true;
					default: false;
				}) ? null : (isNullable(left) ? left : CompilerTypes.nullable(left));
			case TNullable(inner) if (sameType(left, inner)):
				return right;
			default:
		}
		// The first branch's type wins when the second fits it, as Haxe's `unify_min` keeps it: of two function types that
		// each stand for the other (`String->Void` and `Dynamic->Void`), the true branch's.
		if (session.relations.isAssignable(right, left))
			return left;
		if (session.relations.isAssignable(left, right))
			return right;
		return null;
	}

	public function typeLiteral(expression:AstExpression, expectedType:Null<CompilerType>):TypedExpression {
		// A literal where a Null<T> is expected is a T: a sized T or an Int64 gives it its type.
		switch expectedType {
			case TNullable(element = TNativeScalar(_) | TInt64): expectedType = element;
			default:
		}
		return switch expression {
			case IntegerLiteral(value, span) if (expectedType != null && expectedType.match(TNativeScalar("f32"))):
				new TypedExpression(TFloatLiteral(value), expectedType, span);
			case IntegerLiteral(value, span):
				var type = switch expectedType {
					case TInt64: TInt64;
					case TNativeScalar(name) if (name != "f32"): expectedType;
					case _: TInt;
				};
				requireFits(value, type, span);
				new TypedExpression(TIntLiteral(value), type, span);
			case HexBitsLiteral(bits, span):
				var wide = expectedType == null ? null : takesHexValue(compiler.types.Monomorphs.follow(expectedType));
				wide != null ? unsignedHexLiteral(bits, wide, span) : typeLiteral(IntegerLiteral(bits, span),
					expectedType);
			case Int64Literal(value, span): typeInt64Literal(value, expectedType, span);
			case FloatLiteral(value, span):
				var type = switch expectedType {
					case TNativeScalar("f32"): expectedType;
					case _: TFloat;
				};
				new TypedExpression(TFloatLiteral(value), type, span);
			case StringLiteral(value, span): new TypedExpression(TStringLiteral(value), TString, span);
			case BoolLiteral(value, span): new TypedExpression(TBoolLiteral(value), TBool, span);
			case NullLiteral(span): new TypedExpression(TNullLiteral, TNull, span);
			case Unreachable(span): new TypedExpression(TUnreachable, TNever, span);
			case EmptyExpression(span): new TypedExpression(TVoidLiteral, TVoid, span);
			case ErrorExpression(span): new TypedExpression(TNullLiteral, TDynamic, span);
			default: throw new InternalError("ExpressionTyper.typeLiteral requires a literal expression");
		};
	}

	/**
	 * `type` when a `HexBitsLiteral` there is the value its digits write, 2^31 to 2^32 - 1 (ADR 0024): an Int64, UInt32 or
	 * UInt64. Null where it stays the Int its bits are, as Haxe reads it.
	 */
	static function takesHexValue(type:CompilerType):Null<CompilerType>
		return sameType(type, TInt64) || TypeRelations.isUnsignedInteger(type) ? type : null;

	/**
	 * The operands of a binary operator, `a` typed first. A literal operand takes the other operand's type (ADR 0024), so a
	 * `HexBitsLiteral` is typed after the other side, against its type: beside an Int64, UInt32 or UInt64 it is the value
	 * its digits write (`bits & 0xFFFFFFFF`). A comparison (`againstLeft`) types the right operand against the left's type.
	 */
	function typeOperands(a:AstExpression, b:AstExpression, scope:Scope,
			againstLeft:Bool = false):{
				left:TypedExpression,
				right:TypedExpression
			} {
		if (a.match(HexBitsLiteral(_, _)) && !b.match(HexBitsLiteral(_, _))) {
			var right = bodyTyper.typeExpression(b, scope);
			return {left: bodyTyper.typeExpression(a, scope, takesHexValue(right.type)), right: right};
		}
		var left = bodyTyper.typeExpression(a, scope);
		var expected = againstLeft ? left.type : b.match(HexBitsLiteral(_, _)) ? takesHexValue(left.type) : null;
		return {left: left, right: bodyTyper.typeExpression(b, scope, expected)};
	}

	/** The hexadecimal Int literal `value`, negative, as the unsigned value of its 32 bits, of `type` (Int64, UInt32 or UInt64). */
	function unsignedHexLiteral(value:Int, type:CompilerType, span:SourceSpan):TypedExpression {
		if (sameType(type, TNativeScalar("u32")))
			return new TypedExpression(TIntLiteral(value), type, span);
		return typeInt64Literal(haxe.Int64.make(0, value), type, span);
	}

	/** `value` as the nearest Float, from its halves: both compilers' Int64 have `high` and `low`. */
	static function int64ToFloat(value:haxe.Int64):Float {
		var low = value.low;
		return value.high * 4294967296.0 + (low < 0 ? low + 4294967296.0 : low);
	}

	/**
	 * A literal beyond the 32-bit range (ADR 0019): a `Float` where one is expected, an error where an `Int` or a narrower
	 * integer is, and an `Int64` otherwise.
	 */
	function typeInt64Literal(value:haxe.Int64, expectedType:Null<CompilerType>, span:SourceSpan):TypedExpression {
		var expected = expectedType == null ? null : compiler.types.Monomorphs.follow(expectedType);
		switch expected {
			case TFloat:
				return new TypedExpression(TFloatLiteral(int64ToFloat(value)), TFloat, span);
			case TNativeScalar("f32"):
				return new TypedExpression(TFloatLiteral(int64ToFloat(value)), expected, span);
			// A UInt32 above Int's range is its 32 bits; a UInt64 takes any 64 bits, as a hexadecimal literal writes them.
			case TNativeScalar("u32") if (value.high == 0):
				return new TypedExpression(TIntLiteral(value.low), expected, span);
			case TNativeScalar("u64"):
				var bits = new TypedExpression(TInt64Literal(value.high, value.low), TInt64, span);
				return new TypedExpression(TCast(bits), expected, span);
			case TInt | TNativeScalar(_):
				throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
					'Integer literal ${haxe.Int64.toStr(value)} is outside the 32-bit range of Int: it is an Int64',
					span));
			case _:
		}
		return new TypedExpression(TInt64Literal(value.high, value.low), TInt64, span);
	}

	/**
	 * Fills an operand's empty type variable from the other operand, as Haxe does for an operator over a monomorph (`unify_int`):
	 * `x + 1` makes an unannotated argument `x` an Int, `x + 1.5` a Float, `x == "s"` a String, and two unknown operands are Ints.
	 */
	function fixUnknownOperands(left:TypedExpression, right:TypedExpression):{
		left:TypedExpression,
		right:TypedExpression
	} {
		var leftOpen = compiler.types.Monomorphs.isUnbound(left.type),
			rightOpen = compiler.types.Monomorphs.isUnbound(right.type);
		if (leftOpen && rightOpen) {
			compiler.types.Monomorphs.unify(left.type, TInt);
			compiler.types.Monomorphs.unify(right.type, TInt);
		} else if (leftOpen)
			compiler.types.Monomorphs.unify(left.type, right.type);
		else
			compiler.types.Monomorphs.unify(right.type, left.type);
		function resolved(value:TypedExpression):TypedExpression
			return new TypedExpression(value.expression, compiler.types.Monomorphs.resolve(value.type), value.span,
				value.stableFlowValue, value.mapKeySource, value.storageType, value.semanticReference);
		return {left: resolved(left), right: resolved(right)};
	}

	public function arithmetic(a:AstExpression, b:AstExpression, scope:Scope, add:Bool, span:SourceSpan,
			expected:Null<CompilerType>):TypedExpression {
		var operands = typeOperands(a, b, scope);
		return arithmeticTyped(operands.left, operands.right, scope, add, span, expected);
	}

	function arithmeticTyped(left:TypedExpression, right:TypedExpression, scope:Scope, add:Bool, span:SourceSpan,
			expected:Null<CompilerType>):TypedExpression {
		if (compiler.types.Monomorphs.isUnbound(left.type) || compiler.types.Monomorphs.isUnbound(right.type)) {
			var fixed = fixUnknownOperands(left, right);
			left = fixed.left;
			right = fixed.right;
		}
		var overloaded = callResolver.typeAbstractOperator(add ? "+" : "-", [left, right], span, scope);
		if (overloaded != null)
			return overloaded;
		if (expected != null && isNumeric(expected)) {
			if ((switch (left.type) {
				case TDynamic: true;
				default: false;
			}))
				left = bodyTyper.coerce(left, expected, "arithmetic operand",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
			if ((switch (right.type) {
				case TDynamic: true;
				default: false;
			}))
				right = bodyTyper.coerce(right, expected, "arithmetic operand",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		}
		if ((switch (left.type) {
			case TNever: true;
			default: false;
		}) && isNumeric(right.type))
			left = bodyTyper.coerce(left, right.type, "arithmetic operand");
		if ((switch (right.type) {
			case TNever: true;
			default: false;
		}) && isNumeric(left.type))
			right = bodyTyper.coerce(right, left.type, "arithmetic operand");
		if (add && (isStringOperand(left.type) || isStringOperand(right.type))) {
			session.nullSafety.checkConcatenation(left, right, span);
			left = stringify(left, scope);
			right = stringify(right, scope);
			return new TypedExpression(TAdd(left, right), TString, span);
		}
		left = plain(left, Operand(span));
		right = plain(right, Operand(span));
		var dynamicResult = dynamicOperation(add ? "add" : "sub", [left, right], add ? TDynamic : TFloat, span);
		if (dynamicResult != null)
			return dynamicResult;
		if (!isNumeric(left.type) || !isNumeric(right.type))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Arithmetic requires matching numeric operands", span);
		var promoted = promoteNumericOperands(left, right, span);
		return new TypedExpression(add ? TAdd(promoted.left, promoted.right) : TSub(promoted.left, promoted.right),
			promoted.type, span);
	}

	public function logical(a:AstExpression, b:AstExpression, scope:Scope, and:Bool, span:SourceSpan):TypedExpression {
		var left = boolValue(bodyTyper.typeExpression(a, scope)),
			rightScope = FlowAnalysis.narrowedScope(scope, left, and, session.isPureCall),
			right = boolValue(bodyTyper.typeExpression(b, rightScope));
		if (!sameType(left.type, TBool) || !sameType(right.type, TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical operators require Bool operands", span);
		// Control continues either without the right operand (the scope after the left) or after it.
		scope.join([scope, rightScope]);
		return new TypedExpression(and ? TAnd(left, right) : TOr(left, right), TBool, span);
	}

	public function numeric(a:AstExpression, b:AstExpression, scope:Scope, operation:Int,
			span:SourceSpan):TypedExpression {
		var operands = typeOperands(a, b, scope);
		return numericTyped(operands.left, operands.right, scope, operation, span);
	}

	function numericTyped(left:TypedExpression, right:TypedExpression, scope:Scope, operation:Int,
			span:SourceSpan):TypedExpression {
		if (compiler.types.Monomorphs.isUnbound(left.type) || compiler.types.Monomorphs.isUnbound(right.type)) {
			var fixed = fixUnknownOperands(left, right);
			left = fixed.left;
			right = fixed.right;
		}
		var overloaded = callResolver.typeAbstractOperator(operation == 2 ? "*" : "/", [left, right], span, scope);
		if (overloaded != null)
			return overloaded;
		left = plain(left, Operand(span));
		right = plain(right, Operand(span));
		var dynamicResult = dynamicOperation(operation == 2 ? "mul" : "div", [left, right], TFloat, span);
		if (dynamicResult != null)
			return dynamicResult;
		if (!isNumeric(left.type) || !isNumeric(right.type))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Arithmetic requires matching numeric operands", span);
		var promoted = promoteNumericOperands(left, right, span, operation != 2);
		return new TypedExpression(operation == 2 ? TMul(promoted.left, promoted.right) : TDiv(promoted.left,
			promoted.right), promoted.type, span);
	}

	public function modulo(a:AstExpression, b:AstExpression, scope:Scope, span:SourceSpan):TypedExpression {
		var operands = typeOperands(a, b, scope);
		return moduloTyped(operands.left, operands.right, scope, span);
	}

	function moduloTyped(left:TypedExpression, right:TypedExpression, scope:Scope, span:SourceSpan):TypedExpression {
		if (compiler.types.Monomorphs.isUnbound(left.type) || compiler.types.Monomorphs.isUnbound(right.type)) {
			var fixed = fixUnknownOperands(left, right);
			left = fixed.left;
			right = fixed.right;
		}
		var overloaded = callResolver.typeAbstractOperator("%", [left, right], span, scope);
		if (overloaded != null)
			return overloaded;
		left = plain(left, Operand(span));
		right = plain(right, Operand(span));
		var dynamicResult = dynamicOperation("mod", [left, right], TFloat, span);
		if (dynamicResult != null)
			return dynamicResult;
		if (!isNumeric(left.type) || !isNumeric(right.type))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Modulo requires matching numeric operands", span);
		var promoted = promoteNumericOperands(left, right, span);
		if (TypeRelations.integerKind(promoted.type) != null)
			return new TypedExpression(TMod(promoted.left, promoted.right), promoted.type, span);
		// A Float32 remainder is exact in a Float, so it is taken there and narrowed back.
		var remainder = new TypedExpression(TCall("__math_fmod", [
			bodyTyper.coerce(promoted.left, TFloat, "numeric operand"),
			bodyTyper.coerce(promoted.right, TFloat, "numeric operand")
		]), TFloat, span);
		return sameType(promoted.type, TFloat) ? remainder : new TypedExpression(TCast(remainder), promoted.type, span);
	}

	public function bitwise(a:AstExpression, b:AstExpression, scope:Scope, operation:Int,
			span:SourceSpan):TypedExpression {
		var operands = typeOperands(a, b, scope);
		return bitwiseTyped(operands.left, operands.right, scope, operation, span);
	}

	function bitwiseTyped(left:TypedExpression, right:TypedExpression, scope:Scope, operation:Int,
			span:SourceSpan):TypedExpression {
		if (compiler.types.Monomorphs.isUnbound(left.type) || compiler.types.Monomorphs.isUnbound(right.type)) {
			var fixed = fixUnknownOperands(left, right);
			left = fixed.left;
			right = fixed.right;
		}
		var overloaded = callResolver.typeAbstractOperator(["&", "^", "|", "<<", ">>", ">>>"][operation], [left, right],
			span, scope);
		if (overloaded != null)
			return overloaded;

		left = plain(left, Operand(span));
		right = plain(right, Operand(span));
		var dynamicResult = dynamicOperation([
			"bitAnd",
			"bitXor",
			"bitOr",
			"shiftLeft",
			"shiftRight",
			"unsignedShiftRight"
		][operation], [
			left,
			right
		], TInt,
			span);
		if (dynamicResult != null)
			return dynamicResult;
		var leftNumeric = numericRepresentation(left.type),
			rightNumeric = numericRepresentation(right.type);
		if (leftNumeric != null && !sameType(left.type, leftNumeric))
			left = bodyTyper.coerce(left, leftNumeric, "bitwise operand", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		if (rightNumeric != null && !sameType(right.type, rightNumeric))
			right = bodyTyper.coerce(right, rightNumeric, "bitwise operand",
				DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		if (operation >= 3) {
			if (!isIntegerOperand(left.type))
				fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Shift operators require an integer value",
					span);
			if (!sameType(right.type, TInt) && TypeRelations.narrowIntegerRange(right.type) == null)
				fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Shift counts must be Int values", span);
			right = bodyTyper.coerce(right, TInt, "shift count", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
			var shift:TypedExpressionKind = switch operation {
				case 3: TShiftLeft(left, right);
				case 4: TShiftRight(left, right);
				default: TUnsignedShiftRight(left, right);
			};
			return new TypedExpression(shift, left.type, span);
		}

		if (!isIntegerOperand(left.type) || !isIntegerOperand(right.type))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Bitwise operators require integer operands", span);
		var sizedLiteralOperand = isSizedInteger(left.type) ? sizedLiteral(right, left.type) : null;
		if (sizedLiteralOperand != null)
			right = sizedLiteralOperand;
		else {
			sizedLiteralOperand = isSizedInteger(right.type) ? sizedLiteral(left, right.type) : null;
			if (sizedLiteralOperand != null)
				left = sizedLiteralOperand;
		}
		var operandType = integerOperationType(left.type, right.type, span);
		left = bodyTyper.coerce(left, operandType, "bitwise operand", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		right = bodyTyper.coerce(right, operandType, "bitwise operand", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		var expression:TypedExpressionKind = switch operation {
			case 0: TBitAnd(left, right);
			case 1: TBitXor(left, right);
			case 2: TBitOr(left, right);
			default: throw new InternalError("Unknown bitwise operation");
		};
		return new TypedExpression(expression, operandType, span);
	}

	public function comparison(a:AstExpression, b:AstExpression, scope:Scope, operation:Int, span:SourceSpan,
			?symbol:String,
			reversed:Bool = false):TypedExpression {
		var operands = typeOperands(a, b, scope, true);
		return comparisonTyped(operands.left, operands.right, scope, operation, span, symbol, reversed);
	}

	function comparisonTyped(left:TypedExpression, right:TypedExpression, scope:Scope, operation:Int, span:SourceSpan,
			symbol:Null<String>, reversed:Bool):TypedExpression {
		// The operands meet as Haxe unifies them: `None == other` fixes the parameter of one from the other.
		if (compiler.types.Monomorphs.containsUnbound(left.type)
			|| compiler.types.Monomorphs.containsUnbound(right.type)) {
			var fixed = fixUnknownOperands(left, right);
			left = fixed.left;
			right = fixed.right;
		}
		if (symbol == null)
			symbol = operation == 0 ? "<" : operation == 1 ? "<=" : "==";
		var overloaded = callResolver.typeAbstractOperator(symbol, [left, right], span, scope);
		if (overloaded != null)
			return overloaded;
		return compareTyped(left, right, operation, span, reversed, scope);
	}

	/**
	 * A switch expression over a closed enum abstract must cover every declared value, as one over an enum covers every
	 * constructor. Its implicit default throws: a value outside the declared set, such as a native code newer than the
	 * binding, fails at the switch instead of reaching an arm that does not belong to it.
	 */
	function exhaustiveEnumAbstractDefault(subject:CompilerType, seenCases:Map<String, Bool>,
			span:SourceSpan):Null<TypedExpression> {
		var values = bodyTyper.closedEnumAbstractValues(subject);
		if (values == null)
			return null;
		var missing = [for (value in values) if (value.key != "null" && !seenCases.exists(value.key)) value.name];
		if (missing.length > 0)
			fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
				bodyTyper.missingEnumAbstractValues(subject, missing), span);
		return new TypedExpression(TThrowExpression(bodyTyper.unmatchedValue(subject, span)), TNever, span);
	}

	function compareTyped(left:TypedExpression, right:TypedExpression, operation:Int, span:SourceSpan, reversed:Bool,
			?scope:Scope):TypedExpression {
		if (operation == 2) {
			var test = constructorComparison(left, right, span, scope);
			if (test != null)
				return test;
		} else {
			// An ordering reads a nullable number as the number, null as 0, as Haxe does; equality keeps the null.
			left = plain(left, Operand(span));
			right = plain(right, Operand(span));
		}
		var result = compareOperands(left, right, operation, span, reversed);
		return operation == 2 ? enumValueComparison(result) : result;
	}

	/** Compare already-typed fields with the same operator resolution as a source-level `==`. */
	public function compareKnownValues(left:TypedExpression, right:TypedExpression, span:SourceSpan):TypedExpression {
		var overloaded = callResolver.typeAbstractOperator("==", [left, right], span, new Scope());
		return overloaded == null ? compareTyped(left, right, 2, span, false) : overloaded;
	}

	/** Payload-enum equality is a declared value operation, independent of physical storage. */
	function enumValueComparison(comparison:TypedExpression):TypedExpression {
		switch comparison.expression {
			case TEqual(left, right):
				if (isNullOperand(left) || isNullOperand(right))
					return comparison;
				var name = enumNameOf(left.type);
				if (name == null || name != enumNameOf(right.type) || !session.enumDecls.exists(name))
					return comparison;
				var declaration = session.enumDecls.get(name), payload = false;
				for (constructor in declaration.cases)
					if (constructor.params.length > 0)
						payload = true;
				if (!payload)
					return comparison;
				var type = left.type;
				if (!DeclaredConformance.has(session, type, StdlibNames.EQUATABLE))
					fail(DiagnosticCode.CONFORMANCE, 'Enum "$name" does not conform to Equatable', comparison.span);
				var helper = EnumEqualityGenerator.requestName(session, type, session.currentContext.name,
					comparison.span);
				return new TypedExpression(TCall(helper, [left, right]), TBool, comparison.span);
			default:
				return comparison;
		}
	}

	/**
	 * `value == Constructor`, for a constructor without arguments of an enum whose other constructors have some, asks which
	 * constructor the value is, as in Haxe: it compares constructor indices and needs no Equatable conformance. The operand
	 * counts by what it is known to hold, not how it is written: a constructor, or a local never reassigned after being
	 * initialized with one. Null for any other comparison; enums without arguments anywhere already compare that way.
	 */
	function constructorComparison(left:TypedExpression, right:TypedExpression, span:SourceSpan,
			scope:Null<Scope>):Null<TypedExpression> {
		var literal = knownConstructor(right, scope), other = left;
		if (literal < 0) {
			literal = knownConstructor(left, scope);
			other = right;
		}
		var name = enumNameOf(other.type);
		if (literal < 0
			|| name == null
			|| name != enumNameOf((other == left ? right : left).type)
			|| !session.enumDecls.exists(name))
			return null;
		for (constructor in session.enumDecls.get(name).cases)
			if (constructor.params.length > 0)
				return constructorTest(other, literal, span);
		return null;
	}

	/** Whether `value` is the constructor at `index`; a null value is none, so a nullable one is read once and checked first. */
	function constructorTest(value:TypedExpression, index:Int, span:SourceSpan):TypedExpression {
		function indexIs(subject:TypedExpression):TypedExpression
			return new TypedExpression(TEqual(new TypedExpression(TEnumIndex(subject), TInt, span),
				new TypedExpression(TIntLiteral(index), TInt, span)),
				TBool, span);
		var element = switch value.type {
			case TNullable(inner): inner;
			default: return indexIs(value);
		};
		var statements:Array<TypedStatement> = [], held = value;
		if (!value.expression.match(TLocal(_))) {
			var name = new TypedLocal('$$constructor-test:${span.start}:${span.end}');
			statements.push(TVar(name, value, span));
			held = new TypedExpression(TLocal(name), value.type, span);
		}
		var absent = compareOperands(held, new TypedExpression(TNullLiteral, TNull, span), 2, span, false),
			present = new TypedExpression(TNot(absent), TBool, span),
			test = new TypedExpression(TAnd(present, indexIs(new TypedExpression(held.expression, element, span))),
				TBool, span);
		return statements.length == 0 ? test : new TypedExpression(TBlockExpression(statements, test), TBool, span);
	}

	/** The index of the constructor without arguments `expression` is known to be, or -1. */
	function knownConstructor(expression:TypedExpression, scope:Null<Scope>):Int
		return switch expression.expression {
			case TEnumLiteral(_, index): index;
			case TEnumConstruct(_, index, arguments) if (arguments.length == 0): index;
			case TLocal(local) if (scope != null): scope.knownConstructor(local);
			case TStaticField(owner, field): callResolver.staticFinalConstructor(owner, field);
			default: -1;
		};

	/** The enum a plain or nullable enum type names, or null for any other type (an abstract over an enum included). */
	static function enumNameOf(type:CompilerType):Null<String>
		return switch type {
			case TInstance(NominalKind.Enum, name, _): name.name;
			case TNullable(TInstance(NominalKind.Enum, name, _)): name.name;
			default: null;
		};

	static function isNullOperand(expression:TypedExpression):Bool
		return (switch (expression.type) {
			case TNull: true;
			default: false;
		}) || switch expression.expression {
			case TNullLiteral: true;
			case TNullableWrap(value), TCast(value), TParameterConversion(value, _): isNullOperand(value);
			default: false;
		};

	function usesOperatorEquality(type:CompilerType):Bool
		return switch type {
			case TArray(_) | TAnonymous(_, _): false;
			default: DeclaredConformance.usesEquality(session, type);
		};

	/**
	 * `left == right` once both are `type`: by the type's declared equality when it is an interface extending
	 * `Equatable` (a struct compared with such an interface value, say), else by identity, as before.
	 */
	function equalAs(type:CompilerType, left:TypedExpression, right:TypedExpression, span:SourceSpan):TypedExpression {
		if (DeclaredConformance.isEquatableInterface(session, type)) {
			var helper = ValueEqualityGenerator.requestName(session, type, session.currentContext.name, span);
			return new TypedExpression(TCall(helper, [left, right]), TBool, span);
		}
		return new TypedExpression(TEqual(left, right), TBool, span);
	}

	/** `left == right`, one of them null, as the elaboration pass makes it for a type parameter's value at its representation. */
	public function nullComparison(left:TypedExpression, right:TypedExpression, span:SourceSpan):TypedExpression
		return compareOperands(left, right, 2, span, false);

	static function isTypeParameter(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _): true;
			default: false;
		};

	function compareOperands(left:TypedExpression, right:TypedExpression, operation:Int, span:SourceSpan,
			reversed:Bool):TypedExpression {
		if (operation == 2 && TypeRelations.equals(left.type, right.type)) {
			// A plain abstract without an `==` overload compares as its representation.
			var leftValue = DeclaredConformance.abstractEqualityOperand(session, left),
				rightValue = DeclaredConformance.abstractEqualityOperand(session, right);
			if (leftValue != null && rightValue != null)
				return compareOperands(leftValue, rightValue, operation, span, reversed);
		}
		if (operation == 2 && !isNullOperand(left) && !isNullOperand(right))
			for (operand in [left, right]) {
				var valueType = switch operand.type {
					case TNullable(element): element;
					default: operand.type;
				};
				if (session.relations.isStruct(valueType) && !DeclaredConformance.supportsEquality(session, valueType))
					fail(DiagnosticCode.CONFORMANCE,
						'Struct "${compiler.semantic.SemanticSignature.display(valueType)}" does not conform to Equatable',
						span);
			}
		if (operation != 2 && sameType(left.type, TString) && sameType(right.type, TString)) {
			// Compare content in source operand order; reversing the numeric result
			// must not reverse evaluation of side-effecting string expressions.
			var order = new TypedExpression(TCall("__string_compare_full", [left, right]), TInt, span);
			var zero = new TypedExpression(TIntLiteral(0), TInt, span);
			var first = reversed ? zero : order,
				second = reversed ? order : zero;
			return new TypedExpression(operation == 0 ? TLess(first, second) : TLessEqual(first, second), TBool, span);
		}
		if (reversed) {
			var original = left;
			left = right;
			right = original;
		}
		// Whether a type parameter's value can be null is its representation's: the elaboration pass compares it.
		if (operation == 2) {
			var tested = sameType(left.type, TNull) ? right : sameType(right.type, TNull) ? left : null;
			if (tested != null && isTypeParameter(tested.type))
				return new TypedExpression(TParameterOperation(NullComparison, [left, right]), TBool, span);
		}
		if (operation == 2 && ((sameType(left.type, TNull)
			&& !isNullable(right.type)
			&& (switch (right.type) {
				case TNull: false;
				default: true;
			})
				&& !TypeRelations.isReference(right.type)) || (sameType(right.type, TNull)
				&& !isNullable(left.type)
				&& (switch (left.type) {
			case TNull: false;
			default: true;
		})
			&& !TypeRelations.isReference(left.type))))
			return new TypedExpression(TBoolLiteral(false), TBool, span);
		if (operation == 2
			&& ((sameType(left.type, TNull) && session.relations.isStruct(right.type))
			|| (sameType(right.type, TNull) && session.relations.isStruct(left.type))))
			return new TypedExpression(TBoolLiteral(false), TBool, span);
		if (operation == 2) {
			if (sameType(left.type, TNull) && isNullable(right.type))
				left = bodyTyper.coerce(left, right.type, "null comparison");
			else if (sameType(right.type, TNull) && isNullable(left.type))
				right = bodyTyper.coerce(right, left.type, "null comparison");
		}
		// Equality observes nullable operands without binding new locations. In particular, retain the local in a
		// null test so flow narrowing can recognize it; nullable struct copies are made at actual bindings instead.
		if (operation == 2 && isNullable(left.type) && TypeRelations.equals(left.type, right.type)) {
			var declaredNullable = switch left.type {
				case TNullable(element): session.relations.isStruct(element) || usesOperatorEquality(element);
				default: false;
			};
			if ((session.relations.isNullableValueClass(left.type) || declaredNullable) && !isNullOperand(left)
				&& !isNullOperand(right)) {
				var helper = ValueEqualityGenerator.requestName(session, left.type, session.currentContext.name, span);
				return new TypedExpression(TCall(helper, [left, right]), TBool, span);
			}
			return new TypedExpression(TEqual(left, right), TBool, span);
		}
		if (operation == 2) {
			var nullableElement:Null<CompilerType> = switch left.type {
				case TNullable(element)
					if ((session.relations.isStruct(element) || usesOperatorEquality(element))
					&& TypeRelations.equals(element, right.type)): element;
				default: null;
			};
			if (nullableElement != null) {
				right = bodyTyper.coerce(right, left.type, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
				var helper = ValueEqualityGenerator.requestName(session, left.type, session.currentContext.name, span);
				return new TypedExpression(TCall(helper, [left, right]), TBool, span);
			}
			nullableElement = switch right.type {
				case TNullable(element) if ((session.relations.isStruct(element) || usesOperatorEquality(element))
					&& TypeRelations.equals(element, left.type)): element;
				default: null;
			};
			if (nullableElement != null) {
				left = bodyTyper.coerce(left, right.type, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
				var helper = ValueEqualityGenerator.requestName(session, right.type, session.currentContext.name, span);
				return new TypedExpression(TCall(helper, [left, right]), TBool, span);
			}
		}
		if (operation == 2 && sameType(left.type, TString) && sameType(right.type, TString))
			return new TypedExpression(TEqual(left, right), TBool, span);
		if (operation == 2 && sameType(left.type, TBool) && sameType(right.type, TBool))
			return new TypedExpression(TEqual(left, right), TBool, span);
		if (operation == 2)
			switch [left.type, right.type] {
				case [TKeyPath(root, value, _), TKeyPath(otherRoot, otherValue, _)]
					if (TypeRelations.equals(root, otherRoot) && TypeRelations.equals(value, otherValue)):
					new AnonymousTypeRegistry(session).register(left.type);
					return new TypedExpression(TEqual(new TypedExpression(TField(left, "$key"), TString, span),
						new TypedExpression(TField(right, "$key"), TString, span)), TBool,
						span);
				default:
			}
		if (operation == 2 && TypeRelations.equals(left.type, right.type) && usesOperatorEquality(left.type)) {
			var helper = ValueEqualityGenerator.requestName(session, left.type, session.currentContext.name, span);
			return new TypedExpression(TCall(helper, [left, right]), TBool, span);
		}
		// A Dynamic meets a typed value as a Dynamic, as in Haxe: the typed side is boxed and the runtime compares the values.
		// Unboxing the Dynamic instead would make `dynamic == true` fail on a Dynamic holding null or another type.
		if (operation == 2 && sameType(left.type, TDynamic) != sameType(right.type, TDynamic) && !isNullOperand(left)
			&& !isNullOperand(right)) {
			left = bodyTyper.coerce(left, TDynamic, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			right = bodyTyper.coerce(right, TDynamic, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			return new TypedExpression(TEqual(left, right), TBool, span);
		}
		if (operation == 2 && session.relations.isAssignable(left.type, right.type)) {
			left = bodyTyper.coerce(left, right.type, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			return equalAs(right.type, left, right, span);
		}
		if (operation == 2 && session.relations.isAssignable(right.type, left.type)) {
			right = bodyTyper.coerce(right, left.type, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			return equalAs(left.type, left, right, span);
		}
		if (operation == 2
			&& ((sameType(left.type, TNull) && TypeRelations.isReference(right.type))
			|| (sameType(right.type, TNull) && TypeRelations.isReference(left.type)))) {
			if (sameType(left.type, TNull))
				left = new TypedExpression(TNullableWrap(left), right.type, left.span);
			else
				right = new TypedExpression(TNullableWrap(right), left.type, right.span);
			return new TypedExpression(TEqual(left, right), TBool, span);
		}
		if (operation == 2 && (sameType(left.type, TNull) || sameType(right.type, TNull))) {
			var nullableComparison = switch left.type {
				case TNull:
					switch right.type {
						case TNullable(_): true;
						default: false;
					}
				case TNullable(_):
					switch right.type {
						case TNull, TNullable(_): true;
						default: false;
					}
				default: false;
			};
			if (nullableComparison)
				return new TypedExpression(TEqual(left, right), TBool, span);
		}
		// Two class (enum) values are equal when they are one declaration's descriptor, whatever their type arguments.
		if (operation == 2 && TypeValues.descriptorKind(left.type) != null
			&& TypeValues.descriptorKind(left.type) == TypeValues.descriptorKind(right.type))
			return new TypedExpression(TEqual(left, right), TBool, span);
		if (operation == 2 && sameType(left.type, right.type))
			switch left.type {
				case TDynamic, TNativeAbstract(_), TAbstract(_, _, _), TInstance(Class, _, []),
					TInstance(Interface, _, []), TInstance(Enum, _, _),
					TNullable(_), TArray(_), TIterator(_), TMap(_, _), TFunction(_, _, _), TAnonymous(_, _):
					return new TypedExpression(TEqual(left, right), TBool, span);
				default:
			}
		if (operation == 2) {
			var widenedRight = widenToNullableNumeric(right, left.type),
				widenedLeft = widenToNullableNumeric(left, right.type);
			if (widenedRight != null)
				return new TypedExpression(TEqual(left, widenedRight), TBool, span);
			if (widenedLeft != null)
				return new TypedExpression(TEqual(widenedLeft, right), TBool, span);
		}
		var dynamicOrder = dynamicOperation(operation == 0 ? "less" : "lessEqual", [left, right], TBool, span, true);
		if (dynamicOrder != null)
			return dynamicOrder;
		if (!isNumeric(left.type) || !isNumeric(right.type)) {
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Comparison requires matching numeric operands", span);
		}
		var promoted = promoteNumericOperands(left, right, span);
		left = promoted.left;
		right = promoted.right;
		return new TypedExpression(switch operation {
			case 0: TLess(left, right);
			case 1: TLessEqual(left, right);
			default: TEqual(left, right);
		}, TBool, span);
	}

	/**
	 * `value` as a value of the nullable numeric type `other`, when it is a plain number that widens to the type
	 * `other` wraps: `Null<Float> == 40` compares as a Float when the value is there, and is false when it is not.
	 * Ordering comparisons read the nullable as its number instead (compareTyped).
	 */
	function widenToNullableNumeric(value:TypedExpression, other:CompilerType):Null<TypedExpression> {
		var inner = switch other {
			case TNullable(element): element;
			default: return null;
		};
		// Only widenings that lose nothing (an Int into a Float or an Int64, a sized scalar into a type that holds it), or a
		// literal the sized type holds. Int64 and Float stay an explicit conversion.
		var literal = sizedLiteral(value, inner);
		if (literal != null)
			value = literal;
		else if (!session.relations.conversion(value.type, inner)
			.match(IntToFloat | IntToInt64 | Float32ToFloat | IntegerWidening))
			return null;
		return bodyTyper.coerce(bodyTyper.coerce(value, inner, "numeric operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION), other,
			"equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
	}

	function notEqual(a:AstExpression, b:AstExpression, scope:Scope, span:SourceSpan):TypedExpression {
		var operands = typeOperands(a, b, scope, true);
		return notEqualTyped(operands.left, operands.right, scope, span);
	}

	function notEqualTyped(left:TypedExpression, right:TypedExpression, scope:Scope, span:SourceSpan):TypedExpression {
		// The operands meet as Haxe unifies them: `None == other` fixes the parameter of one from the other.
		if (compiler.types.Monomorphs.containsUnbound(left.type)
			|| compiler.types.Monomorphs.containsUnbound(right.type)) {
			var fixed = fixUnknownOperands(left, right);
			left = fixed.left;
			right = fixed.right;
		}
		var overloaded = callResolver.typeAbstractOperator("!=", [left, right], span, scope);
		if (overloaded != null)
			return overloaded;
		return new TypedExpression(TNot(compareTyped(left, right, 2, span, false, scope)), TBool, span);
	}

	function numericRepresentation(type:CompilerType):Null<CompilerType>
		return switch type {
			case TInt, TInt64, TFloat, TNativeScalar("f32" | "i8" | "u8" | "i16" | "u16" | "u32" | "u64"): type;
			case TAbstract(_, _, representation) if (session.relations.isAssignable(type, representation)):
				switch representation {
					case TInt, TInt64, TFloat: representation;
					default: null;
				};
			default: null;
		};

	public function isNumeric(type:CompilerType):Bool
		return numericRepresentation(type) != null;

	function promoteNumericOperands(left:TypedExpression, right:TypedExpression, span:SourceSpan,
			forceFloat:Bool = false):{
				left:TypedExpression,
				right:TypedExpression,
				type:CompilerType
			} {
		var leftNumeric = numericRepresentation(left.type),
			rightNumeric = numericRepresentation(right.type);
		if (leftNumeric == null || rightNumeric == null)
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Arithmetic requires numeric operands", span);
		// A sized operand gives its type to a literal on the other side that it holds (ADR 0024).
		if (!sameType(leftNumeric, rightNumeric)) {
			var literal = sizedLiteral(right, leftNumeric);
			if (literal != null) {
				right = literal;
				rightNumeric = leftNumeric;
			} else {
				literal = sizedLiteral(left, rightNumeric);
				if (literal != null) {
					left = literal;
					leftNumeric = rightNumeric;
				}
			}
		}
		// The operation's type holds both operands: two integers have the smallest integer type that holds both (a division
		// of two that fit in 32 bits is a Float); a Float32 operation stays a Float32 with a Float32 or an integer of up to 16
		// bits, which it holds exactly, and is a Float with any other number; a Float holds no 64-bit integer.
		var single = TNativeScalar("f32");
		var leftInteger = TypeRelations.integerKind(leftNumeric),
			rightInteger = TypeRelations.integerKind(rightNumeric);
		var wide = leftInteger != null && leftInteger.bits == 64 ? leftNumeric : rightInteger != null
			&& rightInteger.bits == 64 ? rightNumeric : null;
		var hasFloat32 = sameType(leftNumeric, single) || sameType(rightNumeric, single);
		var hasFloat = sameType(leftNumeric, TFloat) || sameType(rightNumeric, TFloat);
		if (wide != null && (hasFloat || hasFloat32))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				'${SemanticSignature.display(wide)} and Float arithmetic requires an explicit conversion', span);
		var other = sameType(leftNumeric, single) ? rightInteger : leftInteger;
		var type = if (leftInteger != null && rightInteger != null && (!forceFloat || wide != null))
			integerOperationType(leftNumeric, rightNumeric, span) else if (hasFloat32 && !hasFloat
			&& (sameType(leftNumeric, rightNumeric) || (other != null && other.bits <= 16)))
			single else TFloat;
		return {
			left: bodyTyper.coerce(left, type, "numeric operand", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION),
			right: bodyTyper.coerce(right, type, "numeric operand", DiagnosticCode.OPERATOR_OR_STRING_CONVERSION),
			type: type
		};
	}

	/**
	 * A numeric literal (or its negation) as a literal of the sized type `type`: a Float32, or a narrow integer that holds
	 * its value. Null for any other expression or type.
	 */
	static function sizedLiteral(value:TypedExpression, type:CompilerType):Null<TypedExpression> {
		if (type.match(TNativeScalar("f32")))
			return float32Literal(value);
		var number = integerLiteralValue(value);
		return !isSizedInteger(type) || number == null
			|| !literalFits(number, type) ? null : new TypedExpression(TIntLiteral(number), type, value.span);
	}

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
	function integerOperationType(left:CompilerType, right:CompilerType, span:SourceSpan):CompilerType {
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
	function requireFits(value:Int, type:CompilerType, span:SourceSpan):Void {
		if (literalFits(value, type))
			return;
		var range = TypeRelations.narrowIntegerRange(type),
			bounds = range != null ? '${range.min} to ${range.max}' : sameType(type,
				TNativeScalar("u32")) ? "0 to 4294967295" : "0 to 18446744073709551615";
		fail(DiagnosticCode.VALUE_CONVERSION,
			'Integer literal $value is outside the range of ${SemanticSignature.display(type)} ($bounds)', span);
	}

	/** The value of an integer literal or its negation, or null for any other expression. */
	static function integerLiteralValue(value:TypedExpression):Null<Int>
		return switch value.expression {
			case TIntLiteral(number): number;
			case TNegate(inner):
				var number = integerLiteralValue(inner);
				number == null ? null : -number;
			default: null;
		};

	/** A numeric literal (or its negation) as a Float32 literal, or null for any other expression. */
	static function float32Literal(value:TypedExpression):Null<TypedExpression>
		return switch value.expression {
			case TIntLiteral(number): new TypedExpression(TFloatLiteral(number), TNativeScalar("f32"), value.span);
			case TFloatLiteral(number): new TypedExpression(TFloatLiteral(number), TNativeScalar("f32"), value.span);
			case TNegate(inner):
				var literal = float32Literal(inner);
				literal == null ? null : new TypedExpression(TNegate(literal), literal.type, value.span);
			default: null;
		};

	function isStringConvertible(type:CompilerType):Bool
		return StringConversion.isStringConvertible(session, type);

	/** A `+` with an operand of this type concatenates: a String, or a nullable one. */
	function isStringOperand(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isStringConvertible(inner);
			default: isStringConvertible(type);
		};

	function stringify(value:TypedExpression, scope:Scope):TypedExpression
		return StringConversion.convert(session, value, bodyTyper, scope);

	static function sameType(left:CompilerType, right:CompilerType):Bool
		return TypeRelations.equals(left, right);

	public static function anonymousFields(type:Null<CompilerType>):Null<Array<AnonymousField>> {
		if (type == null)
			return null;
		return switch type {
			case TAnonymous(_, fields): fields;
			default: null;
		};
	}

	static function objectLiteralExpectation(type:Null<CompilerType>):Null<CompilerType> {
		if (type == null)
			return null;
		return switch type {
			case TAnonymous(_, _): type;
			case TNullable(element):
				switch element {
					case TAnonymous(_, _): element;
					default: null;
				}
			default: null;
		};
	}

	function arrayElementExpectation(type:Null<CompilerType>, ?visited:Array<String>):Null<CompilerType> {
		if (type == null)
			return null;
		if (visited == null) visited = [];
		return switch type {
			case TArray(element): element;
			case TNullable(element): arrayElementExpectation(element, visited);
			case TAbstract(_, _, _):
				var key = SemanticSignature.type(type);
				if (visited.indexOf(key) >= 0) return null;
				visited.push(key);
				var representation = session.declarations.conversions.expectedRepresentation(type);
				representation == null ? null : arrayElementExpectation(representation, visited);
			default: null;
		};
	}

	/** The key and value types a map literal takes from `type`: a map's, or those of the map an abstract converts `from`. */
	function mapExpectation(type:Null<CompilerType>,
			?visited:Array<String>):Null<{key:CompilerType, value:CompilerType}> {
		if (type == null)
			return null;
		if (visited == null) visited = [];
		return switch type {
			case TMap(key, value): {key: key, value: value};
			case TNullable(element): mapExpectation(element, visited);
			case TAbstract(_, _, _):
				var key = SemanticSignature.type(type);
				if (visited.indexOf(key) >= 0) return null;
				visited.push(key);
				var representation = session.declarations.conversions.expectedRepresentation(type);
				representation == null ? null : mapExpectation(representation, visited);
			default: null;
		};
	}

	public static function anonymousField(fields:Null<Array<AnonymousField>>, name:String):Null<AnonymousField> {
		if (fields != null)
			for (field in fields)
				if (field.name == name)
					return field;
		return null;
	}

	static function anonymousTypeName(fields:Array<AnonymousField>):String
		return SemanticSignature.anonymousTypeName(fields);

	/** Argument effects were applied while typing them; only the callee itself is checked here. */
	public function isPureCallExpression(call:TypedExpression):Bool
		return switch call.expression {
			case TCall(name, _), TCNativeCall(name, _), TMethodCall(_, name, _): session.isPureCall(name);
			case TCast(inner), TAbiCast(inner), TParameterConversion(inner, _),
				TNoReturn(inner): isPureCallExpression(inner);
			default: false;
		};

	static function isNullable(type:CompilerType):Bool
		return switch type {
			case TNullable(_): true;
			default: false;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
