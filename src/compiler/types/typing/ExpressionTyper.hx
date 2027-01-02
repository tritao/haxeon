package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.doc.DeclarationComments;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstProgram;
import compiler.syntax.Ast.AstSwitchExpressionCase;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.syntax.AstExprList;
import compiler.syntax.AsyncPlan;
import compiler.types.CompilerTypes;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationData;
import compiler.types.NativeTypeDescriptor.NativeTypeDescriptorData;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedCaptureSource;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.Scope;
import compiler.types.typing.calls.CallResolver;
import compiler.types.typing.calls.RestArguments;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.keypaths.KeyPathTyping;
import compiler.types.typing.switches.ExtractorPatterns;
import compiler.types.typing.switches.StructurePatterns;
import compiler.types.typing.switches.SwitchCaseTyper;
import compiler.types.typing.switches.SwitchNullCoverage;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArmId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchCoverageCaseId;
import compiler.types.typing.switches.TupleSwitch;

/** Dispatches source expressions and owns their expression-specific typing rules. */
@:allow(compiler.types.typing.ExpressionOperatorTyper)
@:allow(compiler.types.typing.ExpressionLiteralTyper)
@:allow(compiler.types.typing.ExpressionNativeDescriptorTyper)
class ExpressionTyper {
	final session:TypingSession;
	final conversionResolver:ConversionResolver;
	final callResolver:CallResolver;
	final closureTyper:ClosureTyper;
	final anonymousTypeRegistry:AnonymousTypeRegistry;
	final bodyTyper:BodyTyping;
	var typedAnnotationValues:Map<String, Array<NativeTypeAnnotationData>> = [];
	var declarationComments:Null<DeclarationComments> = null;
	/** Whether the descriptors being described are for their errors alone (`nativeTypeDescriptors`). */
	var checksDescriptorsOnly = false;
	public var softConditionalExpected:Bool = false;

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
	 * The one expression dispatcher: each expression of a body, parsed or built by the typer (`BodyTyper.typeExpressionId`
	 * encodes built syntax first), goes to its focused typing rule or semantic resolver.
	 */
	public function typeColumnarExpressionId(body:AstBody, id:AstExprId, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExprId
		return typeColumnarExpressionInId(body, id, scope, expectedType, inferDynamicLambdaResult);

	/** `name` read as a value, as `typeColumnarExpressionId` types a variable written in the body. */
	public function typeVariableId(name:String, span:SourceSpan, reference:Null<compiler.syntax.Ast.AstReference>,
			scope:Scope):TypedExprId
		return bodyTyper.typeVariableExpressionId(name, span, reference, scope, null);

	function typeColumnarExpressionInId(body:AstBody, id:AstExprId, scope:Scope, ?expectedType:CompilerType,
			inferDynamicLambdaResult:Bool = false):TypedExprId {
		var isSoftExpected = softConditionalExpected;
		softConditionalExpected = false;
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
						body.exprArg0At(condId), scope)))) {
						softConditionalExpected = isSoftExpected;
						return typeColumnarExpressionId(body, body.exprAuxAt(innerId), scope, expectedType,
							inferDynamicLambdaResult);
					}
				}
				if (meta == Tested && body.exprKindAt(innerId) == KSafeCast)
					return callResolver.builtinFunctions
						.typeTestedCastId(body.decodeExpression(body.exprArg0At(innerId)),
						body.typeAt(body.exprArg1At(innerId)), span, scope);
				session.currentContext.scopeMetadata(meta, 1);
				var value:TypedExprId;
				try {
					softConditionalExpected = isSoftExpected;
					value = typeColumnarExpressionId(body, innerId, scope, expectedType, inferDynamicLambdaResult);
				} catch (error:Exception) {
					softConditionalExpected = false;
					session.currentContext.scopeMetadata(meta, -1);
					throw error;
				}
				session.currentContext.scopeMetadata(meta, -1);
				value;
			case KIntegerLiteral:
				ExpressionLiteralTyper.emitIntLiteralId(this, body.exprArg0At(id), expectedType, span);
			case KFloatLiteral:
				ExpressionLiteralTyper.emitFloatLiteralId(this, body.floats[body.exprArg0At(id)], expectedType, span);
			case KQuantityLiteral:
				var resolved = AbstractUnits.resolveQuantityLiteral(session, bodyTyper,
					body.strings[body.exprArg0At(id)], body.strings[body.exprArg1At(id)], expectedType, span);
				b.emitAbiCastId(b.emitFloatLiteral(resolved.value, TFloat, span), resolved.type, span);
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
			case KCall if (body.strings[body.exprArg0At(id)] == AsyncPlan.MAKE):
				typeAsyncTaskId(body, id, scope);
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
				typeColumnarConditionalId(body, id, scope, expectedType, isSoftExpected);
			case KArrayLiteral:
				ExpressionLiteralTyper.typeColumnarArrayLiteralId(this, body, id, scope, expectedType);
			case KMapLiteral:
				ExpressionLiteralTyper.typeColumnarMapLiteralId(this, body, id, scope, expectedType);
			case KBlockExpression:
				bodyTyper.typeColumnarBlockExpressionId(body, id, scope, expectedType, isSoftExpected);
			case KNew:
				typeColumnarNewId(body, id, scope, expectedType);
			case KClosureCall:
				typeColumnarClosureCallId(body, id, scope, expectedType);
			case KPostfixIncrement:
				ExpressionOperatorTyper.typeColumnarPostfixIncrementId(this, body, id, scope);
			case KHexBitsLiteral:
				ExpressionLiteralTyper.emitHexBitsLiteralId(this, body.exprArg0At(id), expectedType, span);
			case KInt64Literal:
				ExpressionLiteralTyper.emitInt64LiteralId(this, body.exprArg0At(id), body.exprArg1At(id), expectedType,
					span);
			case KNewArray:
				ExpressionLiteralTyper.finishNewArrayId(this, typeColumnarExpressionId(body, body.exprArg1At(id),
					scope), body.typeAt(body.exprArg0At(id)), span);
			case KNewMap:
				ExpressionLiteralTyper.emitNewMapId(this, body.typeAt(body.exprArg0At(id)),
					body.typeAt(body.exprArg1At(id)), span);
			case KCheckType:
				var targetType = bodyTyper.lowerType(body.typeAt(body.exprArg1At(id)), span);
				var vId = typeColumnarExpressionId(body, body.exprArg0At(id), scope, targetType);
				bodyTyper.coerceId(vId, targetType, "type check", DiagnosticCode.TYPE_CONSTRAINT, Cast(span));
			case KThrowExpression:
				b.emitThrowExprId(ThrownValue.ofId(session, bodyTyper, b,
					typeColumnarExpressionId(body, body.exprArg0At(id), scope), span), span);
			case KBreakExpression:
				emitLoopJumpId(true, span);
			case KContinueExpression:
				emitLoopJumpId(false, span);
			case KNot:
				ExpressionOperatorTyper.finishNotId(this, typeColumnarExpressionId(body, body.exprArg0At(id), scope),
					span, scope);
			case KNegate:
				var innerId:AstExprId = body.exprArg0At(id);
				var negateExpected = switch expectedType {
					case TNullable(element = TNativeScalar(_)): element;
					default: expectedType;
				};
				if (body.exprKindAt(innerId) == KQuantityLiteral) {
					var resolved = AbstractUnits.resolveQuantityLiteral(session, bodyTyper,
						body.strings[body.exprArg0At(innerId)], body.strings[body.exprArg1At(innerId)],
						expectedType, span);
					b.emitAbiCastId(b.emitFloatLiteral(-resolved.value, TFloat, span), resolved.type, span);
				} else if (negateExpected != null && ExpressionOperatorTyper.isSizedInteger(negateExpected)
					&& (body.exprKindAt(innerId) == KIntegerLiteral || body.exprKindAt(innerId) == KHexBitsLiteral)) {
					var number = body.exprArg0At(innerId);
					ExpressionOperatorTyper.requireFits(-number, negateExpected, span);
					b.emitIntLiteral(-number, negateExpected, span);
				} else
					ExpressionOperatorTyper.finishNegateId(this, typeColumnarExpressionId(body, innerId, scope,
						ExpressionOperatorTyper.negateExpectedType(this, negateExpected)), span, scope);
			case KAdd | KSub | KMul | KDiv | KMod | KBitAnd | KBitXor | KBitOr | KShiftLeft | KShiftRight
				| KUnsignedShiftRight | KLess | KLessEqual | KGreater | KGreaterEqual | KEqual | KNotEqual:
				var leftId:AstExprId = body.exprArg0At(id);
				var rightId:AstExprId = body.exprArg1At(id);
				var againstLeft = kind == KLess || kind == KLessEqual || kind == KGreater || kind == KGreaterEqual
					|| kind == KEqual || kind == KNotEqual;
				var lId:TypedExprId;
				var rId:TypedExprId;
				if (body.exprKindAt(leftId) == KHexBitsLiteral && body.exprKindAt(rightId) != KHexBitsLiteral) {
					rId = typeColumnarExpressionId(body, rightId, scope);
					lId = typeColumnarExpressionId(body, leftId, scope,
						ExpressionLiteralTyper.takesHexValue(b.exprTypeAt(rId)));
				} else {
					lId = typeColumnarExpressionId(body, leftId, scope);
					var rightExpected = againstLeft ? b.exprTypeAt(lId)
						: (body.exprKindAt(rightId) == KHexBitsLiteral
						? ExpressionLiteralTyper.takesHexValue(b.exprTypeAt(lId))
						: null);
					rId = typeColumnarExpressionId(body, rightId, scope, rightExpected);
				}
				switch kind {
					case KAdd: ExpressionOperatorTyper.finishFastBinaryId(this, lId, rId, scope, KAdd, span,
						expectedType);
					case KSub: ExpressionOperatorTyper.finishFastBinaryId(this, lId, rId, scope, KSub, span,
						expectedType);
					case KMul: ExpressionOperatorTyper.finishFastBinaryId(this, lId, rId, scope, KMul, span,
						expectedType);
					case KDiv: ExpressionOperatorTyper.finishFastDivId(this, lId, rId, scope, span, expectedType);
					case KMod: ExpressionOperatorTyper.finishFastBinaryId(this, lId, rId, scope, KMod, span,
						expectedType);
					case KBitAnd: ExpressionOperatorTyper.finishFastBitwiseId(this, lId, rId, scope, 0, KBitAnd, span);
					case KBitXor: ExpressionOperatorTyper.finishFastBitwiseId(this, lId, rId, scope, 1, KBitXor, span);
					case KBitOr: ExpressionOperatorTyper.finishFastBitwiseId(this, lId, rId, scope, 2, KBitOr, span);
					case KShiftLeft: ExpressionOperatorTyper.finishFastBitwiseId(this, lId, rId, scope, 3, KShiftLeft,
						span);
					case KShiftRight: ExpressionOperatorTyper.finishFastBitwiseId(this, lId, rId, scope, 4,
						KShiftRight, span);
					case KUnsignedShiftRight: ExpressionOperatorTyper.finishFastBitwiseId(this, lId, rId, scope, 5,
						KUnsignedShiftRight, span);
					case KLess: ExpressionOperatorTyper.finishFastOrderId(this, lId, rId, scope, 0, KLess, false, span);
					case KLessEqual: ExpressionOperatorTyper.finishFastOrderId(this, lId, rId, scope, 1, KLessEqual,
						false, span);
					case KGreater: ExpressionOperatorTyper.finishFastOrderId(this, lId, rId, scope, 0, KLess, true,
						span);
					case KGreaterEqual: ExpressionOperatorTyper.finishFastOrderId(this, lId, rId, scope, 1, KLessEqual,
						true, span);
					case KEqual: ExpressionOperatorTyper.finishFastEqualityId(this, lId, rId, scope, false, span);
					case KNotEqual: ExpressionOperatorTyper.finishFastEqualityId(this, lId, rId, scope, true, span);
					default: throw new InternalError("Unexpected binary kind");
				}
			case KTextOf:
				var vId = typeColumnarExpressionId(body, body.exprArg0At(id), scope, TDynamic);
				if (b.exprTypeAt(vId).match(TString))
					vId;
				else
					StringConversion.convertId(session, vId, bodyTyper, scope);
			case KObjectLiteral:
				ExpressionLiteralTyper.typeColumnarObjectLiteralId(this, body, id, scope, expectedType);
			case KObjectInitializer:
				ExpressionLiteralTyper.typeColumnarObjectInitializerId(this, body, id, scope, expectedType);
			case KRecordUpdate:
				ExpressionLiteralTyper.typeColumnarRecordUpdateId(this, body, id, scope);
			case KLambda:
				var isAsyncLambda = AstBody.decodeOptBool(body.lambdaAt(id).isAsync) == true;
				typedValueId(closureTyper.typeLambdaId(body.decodeLambdaArguments(id), body,
					body.exprArg1At(id), body.exprAuxAt(id), body.strings[body.lambdaAt(id).identity], span, scope,
					expectedType, inferDynamicLambdaResult, session.currentContext, null, null, isAsyncLambda));
			case KSwitchExpression:
				typedValueId(typeSwitchExpressionId(body, id, scope, expectedType));
			case KAssignmentValue:
				typedValueId(bodyTyper.typeAssignmentValueId(body, body.exprArg0At(id), span, scope));
			case KAnd | KOr:
				var isAnd = kind == KAnd;
				var lId = ExpressionOperatorTyper.requireBoolOperandId(this,
					typeColumnarExpressionId(body, body.exprArg0At(id), scope), span);
				var rightScope = FlowAnalysis.narrowedScopeId(scope, b, lId, isAnd, session);
				var effects = rightScope.trackInvalidations();
				var rId = ExpressionOperatorTyper.requireBoolOperandId(this,
					typeColumnarExpressionId(body, body.exprArg1At(id), rightScope), span);
				var joined = ExpressionOperatorTyper.logicalJoinId(this, lId, rId, scope, rightScope, isAnd, span);
				b.setOperandEffects(joined, effects);
				joined;
			default:
				typeDecodedFormId(body, id, scope, expectedType, inferDynamicLambdaResult);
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
			case KBlockExpression: containsNullLiteralColumnar(body, body.exprAuxAt(id));
			case KAnnotatedExpression: containsNullLiteralColumnar(body, body.exprArg1At(id));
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
				if (b.exprTypeAt(idxId).match(TInt)) {
					// An element a check refined (`values[0] != null`) reads as the refined type, as `typeIndexOnTypedId` reads it.
					var elementId = b.emitIndexIds(arrId, idxId, elem, span);
					if (FlowAnalysis.readsOwnSlotId(b, arrId, scope))
						b.setExprStableFlowAt(elementId);
					return FlowAnalysis.refinedAccessId(b, scope, elementId);
				}
				return typeIndexOnTypedId(arrId, idxId, body, offsetExprId, span, scope);
			case TMap(key, value):
				DeclaredConformance.requireMapRuntime(session, key, value, span);
				var idxId = typeColumnarExpressionId(body, offsetExprId, scope);
				var typedKeyId = bodyTyper.coerceId(idxId, key, "map key", DiagnosticCode.ASSIGNMENT_OR_BINDING,
					ParameterOf("get", "k"));
				return FlowAnalysis.mapReadId(b, scope, arrId, typedKeyId, value, span);
			default:
		}
		return typeIndexOnTypedId(arrId, TypedExprId.NONE, body, offsetExprId, span, scope);
	}

	function typeColumnarRangeId(body:AstBody, id:AstExprId, scope:Scope):TypedExprId {
		var span = body.exprSpanAt(id);
		return finishRangeId(typeColumnarExpressionId(body, body.exprArg0At(id), scope, TInt),
			typeColumnarExpressionId(body, body.exprArg1At(id), scope, TInt), span);
	}

	function finishRangeId(rawStartId:TypedExprId, rawEndId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var sId = ConversionResolver.plainValueId(rawStartId, bodyTyper, Operand(span));
		var eId = ConversionResolver.plainValueId(rawEndId, bodyTyper, Operand(span));
		if (!b.exprTypeAt(sId).match(TInt) || !b.exprTypeAt(eId).match(TInt))
			fail(DiagnosticCode.INDEX_OR_ITERATION, "Range bounds must be Int values", span);
		return b.emitRangeId(sId, eId, CompilerTypes.ITERATOR_INT, span);
	}

	function typeColumnarCastId(body:AstBody, id:AstExprId, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var valExprId:AstExprId = body.exprArg0At(id);
		var typeId = body.exprArg1At(id);
		var target:Null<AstType> = typeId < 0 ? null : body.typeAt(typeId);
		var span = body.exprSpanAt(id);
		var targetType = target == null ? (expectedType == null ? TDynamic : expectedType) : bodyTyper.lowerType(target,
			span);
		var castHint = target == null || ExpressionOperatorTyper.isSizedInteger(targetType) ? null : targetType;
		if (castHint != null)
			softConditionalExpected = true;
		var vId = typeColumnarExpressionId(body, valExprId, scope, castHint);
		return finishCastId(vId, target, targetType, span);
	}

	function finishCastId(vId:TypedExprId, target:Null<AstType>, targetType:CompilerType, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		// A cast makes a value of its target without constructing one, so an enum specialization it names is asked for here,
		// as `typedValue` asks for a value's type.
		session.enumRepresentations.discover(targetType);
		if (target != null)
			session.nullSafety.checkConversionId(b, vId, targetType, Cast(span));
		var vt = b.exprTypeAt(vId);
		if (vt.match(TNever))
			return bodyTyper.coerceId(vId, targetType, "cast", DiagnosticCode.TYPE_CONSTRAINT);
		// A null is no structure's foreign object, so its Dynamic opens nothing (ADR 0040).
		var castsNull = vt.match(TNull);
		if (castsNull) {
			if (session.relations.isAssignable(vt, targetType))
				return coerceCastNullId(vId, targetType);
			vId = coerceCastNullId(vId, TDynamic);
			vt = b.exprTypeAt(vId);
		}
		// Where a type parameter is on either side, what the cast makes depends on what the parameter stands for (a Dynamic
		// value cast to a structure keeps or copies the record): it is recorded, and the elaboration pass makes it.
		if (TypeRepresentation.mentionsTypeParameter(vt) || TypeRepresentation.mentionsTypeParameter(targetType)) {
			if (!castsNull)
				conversionResolver.recordStructureOpenings(vt, targetType);
			return b.emitParameterConversionId(vId, Cast, targetType, span, b.exprStableFlowAt(vId));
		}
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
		if (!castsNull)
			conversionResolver.recordStructureOpenings(b.exprTypeAt(vId), targetType);
		return conversionResolver.adaptFunctionId(b, vId, targetType, span, !castsNull);
	}

	function typeColumnarConditionalId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>, isSoftExpected:Bool = false):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var predId:AstExprId = body.exprArg0At(id),
			trueExprId:AstExprId = body.exprArg1At(id),
			falseExprId:AstExprId = body.exprAuxAt(id),
			span = body.exprSpanAt(id),
			hardExpected = isSoftExpected ? null : expectedType;
		var rawCondId = typeColumnarExpressionId(body, predId, scope, TBool);
		var condId = ConversionResolver.boolValueId(rawCondId, bodyTyper, Condition("if"));
		if (!sameType(b.exprTypeAt(condId), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Conditional expression requires a Bool condition", span);
		var trueScope = FlowAnalysis.narrowedScopeId(scope, b, condId, true, session),
			falseScope = FlowAnalysis.narrowedScopeId(scope, b, condId, false, session),
			contextualType = expectedType;
		if (contextualType == null) {
			contextualType = bodyTyper.contextualColumnarExpressionType(body, trueExprId, trueScope);
			if (contextualType == null)
				contextualType = bodyTyper.contextualColumnarExpressionType(body, falseExprId, falseScope);
		}
		if (hardExpected == null && contextualType != null && !isNullable(contextualType)
			&& !contextualType.match(TNull)
			&& (containsNullLiteralColumnar(body, trueExprId) || containsNullLiteralColumnar(body, falseExprId)))
			contextualType = CompilerTypes.nullable(contextualType);
		var earlyFalseId:TypedExprId = TypedExprId.NONE;
		if (contextualType == null && ExpressionLiteralTyper.isEmptyLiteralColumnar(body, trueExprId)) {
			earlyFalseId = typeColumnarExpressionId(body, falseExprId, falseScope);
			var eft = b.exprTypeAt(earlyFalseId);
			if (!eft.match(TNull) && !eft.match(TNever))
				contextualType = eft;
		}
		if (hardExpected == null && !ExpressionLiteralTyper.objectLiteralFits(body, trueExprId, contextualType))
			contextualType = null;
		if (hardExpected == null && contextualType != null)
			softConditionalExpected = true;
		var trueId = typeColumnarExpressionId(body, trueExprId, trueScope, contextualType),
			trueType = b.exprTypeAt(trueId),
			falseHasNull = containsNullLiteralColumnar(body, falseExprId),
			branchExpected = (hardExpected == null && !trueType.match(TNull) && !trueType.match(TNever)
				&& ExpressionLiteralTyper.objectLiteralFits(body, falseExprId, trueType))
				? (falseHasNull ? CompilerTypes.nullable(trueType) : trueType) : (hardExpected != null ? hardExpected
				: (ExpressionLiteralTyper.objectLiteralFits(body, falseExprId, expectedType) ? expectedType : null));
		if (hardExpected == null && branchExpected != null)
			softConditionalExpected = true;
		var falseId = earlyFalseId != TypedExprId.NONE ? earlyFalseId : typeColumnarExpressionId(body, falseExprId,
			falseScope, branchExpected),
			resultType = hardExpected == null ? commonResultType(trueType, falseId, trueId) : hardExpected;
		if (resultType == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
				"Conditional branches must have matching types", span));
		trueId = branchResultId(trueId, resultType, "conditional branch");
		falseId = branchResultId(falseId, resultType, "conditional branch");
		scope.join(continuingPaths([trueScope, falseScope], [b.exprTypeAt(trueId), b.exprTypeAt(falseId)]));
		return b.emitConditional(condId, trueId, falseId, resultType, span);
	}

	/** The task that a lowered `async` body makes, of the closure of its step (`AsyncLowerer.build`). */
	function typeAsyncTaskId(body:AstBody, id:AstExprId, scope:Scope):TypedExprId {
		var context = session.currentContext, task = context.asyncTaskType, b = bodyTyper.activeBuilder;
		if (task == null)
			throw new InternalError("A task is made outside an async body");
		var step:AstExprId = body.poolAt(body.exprArg1At(id));
		var parts = closureTyper.typeLambdaParts(body.decodeLambdaArguments(step), body, body.exprArg1At(step),
			body.exprAuxAt(step), body.strings[body.lambdaAt(step).identity], body.exprSpanAt(step), scope,
			TFunction([CompilerTypes.instance(NominalKind.Class, DeclarationId.of(StdlibNames.FUTURE_STATE), [])],
			TNullable(AsyncLowerer.outcomeOf(task)), []), false, context);
		if (parts.environment == null)
			throw new InternalError("The step of an async body has no environment");
		// What became a field of the task is no local of the function that makes it.
		b.dropDeclarations([for (capture in parts.captures) if (capture.source == CaptureUnset) capture.local]);
		return b.emitCall1(AsyncPlan.MAKE,
			b.emitLambda(parts.name, parts.environment, parts.captures, parts.type, parts.span), task,
			body.exprSpanAt(id));
	}

	function typeColumnarNewId(body:AstBody, id:AstExprId, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var typeName = body.strings[body.exprArg0At(id)];
		var argStartSrc = body.exprArg1At(id), argCount = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		var fast = tryFastNewId(typeName, body, argStartSrc, argCount,
			!hasColumnarNamedOrSpreadArgs(body, argStartSrc, argCount), span, scope);
		if (fast != TypedExprId.NONE)
			return fast;
		var constructedId = callResolver.constructions.typeConstructionId(typeName, [],
			new AstExprList(body, argStartSrc, argCount), span, scope, expectedType, false);
		if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
			session.invalidateUnknownCall(scope);
		return constructedId;
	}

	function tryFastNewId(typeName:String, body:AstBody, argStartSrc:Int, argCount:Int, plainArgs:Bool,
			span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var decl = session.classDecls.header(typeName);
		if (decl != null && decl.isStruct != true && decl.isAbstract != true && decl.isExtern != true
			&& (decl.typeParameters == null || decl.typeParameters.length == 0)
			&& !session.declarations.abstracts.exists(typeName)
			&& !session.hasInterface(typeName)
			&& plainArgs) {
			var ctorKey = typeName + ".new";
			var ctor = session.signatureOf(ctorKey);
			if (ctor != null && argCount == ctor.arguments.length && !hasRestArg(ctor)) {
				var expectedCount = ctor.arguments.length;
				var ok = true;
				var argTypes:Null<Array<CompilerType>> = null;
				if (expectedCount > 0) {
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
					// What it extends and implements may fix type parameters (`extends Box<Point>`).
					ConversionResolver.recordTypeParameterInstantiations(session, typeName, [], []);
					var mark = b.markExprs();
					if (argTypes != null)
						for (i in 0...expectedCount) {
							var expected = argTypes[i];
							var rawId = typeColumnarExpressionId(body, body.poolAt(argStartSrc + i), scope,
								expected);
							b.pushExpr(bodyTyper.coerceArgumentId(rawId, expected, ctorKey, i + 1));
						}
					var argStart = b.commitExprs(mark);
					var resType:CompilerType = CompilerTypes.bareInstance(NominalKind.Class,
						DeclarationId.of(typeName));
					var resId = b.emitNewIds(typeName, true, argStart,
						expectedCount, resType, span);
					if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
						session.invalidateUnknownCall(scope);
					return resId;
				}
			}
		}
		return TypedExprId.NONE;
	}

	function typeColumnarClosureCallId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var calleeExprId:AstExprId = body.exprArg0At(id);
		var argStartSrc = body.exprArg1At(id), argCount = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		var calleeKind = body.exprKindAt(calleeExprId);
		if (!hasColumnarNamedOrSpreadArgs(body, argStartSrc, argCount)
			&& (calleeKind == KVariable || calleeKind == KDeclaredVariable || calleeKind == KTemporaryVariable)) {
			var fast = tryFastClosureCallId(typeColumnarExpressionId(body, calleeExprId, scope), body, argStartSrc,
				argCount, span, scope);
			if (fast != TypedExprId.NONE)
				return fast;
		}
		return callResolver.functionValues.typeClosureCallId(body, calleeExprId,
			new AstExprList(body, argStartSrc, argCount), span, scope, null, true, expectedType);
	}

	function tryFastClosureCallId(calleeId:TypedExprId, body:AstBody, argStartSrc:Int, argCount:Int, span:SourceSpan,
			scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		switch b.exprTypeAt(calleeId) {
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
						var rawId = typeColumnarExpressionId(body, body.poolAt(argStartSrc + i), scope, expected);
						b.pushExpr(bodyTyper.coerceArgumentId(rawId, expected, "closure", i + 1));
					}
					var argStart = b.commitExprs(mark);
					session.invalidateUnknownCall(scope);
					scope.invalidateAllExpressions();
					return b.emitClosureCallIds(calleeId, argStart, argCount, resType, span);
				}
			default:
		}
		return TypedExprId.NONE;
	}

	function emitLoopJumpId(isBreak:Bool, span:SourceSpan):TypedExprId {
		if (session.currentContext.loopDepth == 0)
			fail(DiagnosticCode.LOOP_CONTROL,
				isBreak ? "break is only valid inside a loop" : "continue is only valid inside a loop", span);
		return isBreak
			? bodyTyper.activeBuilder.emitBreakExprId(span) : bodyTyper.activeBuilder.emitContinueExprId(span);
	}

	function branchResultId(valueId:TypedExprId, resultType:CompilerType, context:String):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(valueId);
		if (!resultType.match(TVoid) || vt.match(TVoid) || vt.match(TNever))
			return bodyTyper.coerceId(valueId, resultType, context, DiagnosticCode.TYPE_CONSTRAINT,
				Assignment(b.exprSpanAt(valueId)));
		var vSpan = b.exprSpanAt(valueId);
		// A null literal has no effect to keep, and no type to lower it at.
		if (b.exprKindAt(valueId) == KNullLiteral)
			return b.emitVoidLiteral(TVoid, vSpan);
		var mark = b.markStmts();
		b.pushStmt(b.emitExpressionStmtId(valueId, vSpan));
		var start = b.commitStmts(mark);
		return b.emitBlockExpr(start, 1, b.emitVoidLiteral(TVoid, vSpan), TVoid, vSpan);
	}

	static function hasRestArg(fn:compiler.syntax.Ast.AstFunction):Bool {
		for (param in fn.arguments)
			if (RestArguments.isRest(param.type))
				return true;
		return false;
	}

	/** The remaining forms `typeColumnarExpressionInId` types by decoding from `body`. */
	function typeDecodedFormId(body:AstBody, id:AstExprId, scope:Scope, expectedType:Null<CompilerType>,
			inferDynamicLambdaResult:Bool):TypedExprId {
		switch body.decodeExpression(id) {
			case Propagate(value, span):
				return typedValueId(propagateId(value, span, scope, expectedType));
			case Await(value, span):
				if (!session.currentContext.inAsyncLowering)
					throw new CompileError(new Diagnostic(DiagnosticCode.DECLARATION_OR_MODIFIER,
						"`await` can only be used inside an `async` function", span));
				var futId = bodyTyper.typeExpressionId(value, scope);
				var futType = compiler.types.Monomorphs.follow(bodyTyper.activeBuilder.exprTypeAt(futId));
				switch futType {
					case TInstance(NominalKind.Class, decl, args)
						if (decl.name == StdlibNames.FUTURE && args.length == 1):
						return typedValueId(futId);
					case TMonomorph(cell):
						var elem = session.monomorphs.create("awaited future value", span);
						var expectedFuture = TInstance(NominalKind.Class, DeclarationId.of(StdlibNames.FUTURE),
							[elem != null ? elem : TDynamic]);
						cell.bound = expectedFuture;
						return typedValueId(futId);
					default:
						throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
							'`await` expects `std.async.Future<T>`, got `${SemanticSignature.type(futType)}`', span));
				}
			case Capture(_, _, span):
				throw new CompileError(new Diagnostic(DiagnosticCode.PATTERN_OR_DEFER,
					"A capture `name = pattern` binds only where the pattern itself is matched", span));
			case Spread(_, span):
				throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
					"A spread `...values` passes a rest argument, as a call's last argument", span));
			case NamedArgument(name, _, span):
				throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
					'A named argument `$name:` passes a declared function\'s parameter; this call has no parameter names',
					span));
			case DefaultArgument(_):
				throw new InternalError("A default argument placeholder reached expression typing");
			case Extractor(_, _, span):
				throw new CompileError(new Diagnostic(DiagnosticCode.PATTERN_OR_DEFER,
					"An extractor `expression => pattern` matches only as a switch case", span));
			case IsType(value, NamedType(name), span):
				return typedValueId(callResolver.builtinFunctions.typeTypeTestId(value, name, false, span, scope));
			case SafeCast(value, type, span):
				return typedValueId(callResolver.builtinFunctions.typeSafeCastId(value, type, span, scope));
			case IsType(_, _, _): throw new InternalError("`is` is parsed with a type name");
			case ArrayComprehension(keyName, valueName, iterable, predicate, value, flattened, span, keySpan,
				valueSpan):
				return typedValueId(ExpressionLiteralTyper.typeArrayComprehensionId(this, keyName, valueName, iterable,
					predicate, value, flattened, span, keySpan, valueSpan, scope, expectedType));
			case MapComprehension(keyName, valueName, iterable, predicate, key, value, span, keySpan, valueSpan):
				return typedValueId(ExpressionLiteralTyper.typeMapComprehensionId(this, keyName, valueName, iterable,
					predicate, key, value, span, keySpan, valueSpan, scope, expectedType));
			case NativeLayoutQuery(kind, type, field, span):
				return typedValueId(ExpressionNativeDescriptorTyper.typeNativeLayoutQueryId(this, kind, type, field,
					span, scope));
			case KeyPathLiteral(root, fields, span):
				return typedValueId(KeyPathTyping.literalId(session, bodyTyper.activeBuilder, root, fields, span));
			case NewGeneric(typeName, typeArguments, arguments, span):
				var constructedId = callResolver.constructions.typeConstructionId(typeName, typeArguments,
					AstExprList.ofSyntax(arguments), span,
					scope, expectedType, true);
				if (!session.isPureCall(compiler.types.analysis.PurityInference.constructorFact(typeName)))
					session.invalidateUnknownCall(scope);
				return typedValueId(constructedId);
			case GenericCall(written, typeArguments, span):
				return typedValueId(callResolver.callArguments.typeGenericCallId(written, typeArguments, span, scope,
					expectedType));
			case other:
				throw new InternalError("Expression typing has no rule for this form",
					compiler.syntax.Parser.expressionSpan(other));
		}
	}

	public function typedValueId(id:TypedExprId):TypedExprId {
		var b = bodyTyper.activeBuilder, type = b.exprTypeAt(id);
		if (session.monomorphs.active() && compiler.types.Monomorphs.contains(type)) {
			type = compiler.types.Monomorphs.resolve(type);
			id = b.cloneExprWithType(id, type);
		}
		session.enumRepresentations.discover(type);
		return id;
	}

	/** `sizeof`, `alignof`, `offsetof` or `typeInfo` (`kind`) of `resolved`, which is no type parameter. */
	public function layoutQueryId(kind:compiler.syntax.Ast.NativeLayoutQueryKind, resolved:CompilerType,
			field:Null<String>, span:SourceSpan):TypedExprId
		return ExpressionNativeDescriptorTyper.layoutQueryId(this, kind, resolved, field, span);

	/**
	 * Whether a layout query (`sizeof<T>()`, `alignof<T>()`, `offsetof`, `typeInfo<T>()`) is of a type parameter, whose layout is
	 * each specialization's.
	 */
	public static function deferredLayout(type:CompilerType):Bool
		return ExpressionNativeDescriptorTyper.deferredLayout(type);

	/** The type of `typeInfo<T>()`'s value, which the module that makes it declares. */
	public function typeInfoType(span:SourceSpan):CompilerType
		return ExpressionNativeDescriptorTyper.typeInfoType(this, span);

	/** The descriptor `typeInfo` gives of `resolved`, an error at `span` when it has none. */
	public function requireNativeTypeDescriptor(resolved:CompilerType, span:SourceSpan):NativeTypeDescriptorData
		return ExpressionNativeDescriptorTyper.requireNativeTypeDescriptor(this, resolved, span);

	/** Descriptors for every source struct and legacy C record in this typed program; none, only their errors, unless `emitted`. */
	public function nativeTypeDescriptors(emitted:Bool):Array<NativeTypeDescriptorData>
		return ExpressionNativeDescriptorTyper.nativeTypeDescriptors(this, emitted);

	/** Shares the parent typer's prepared annotation values with a class-body worker (immutable after `prepareNativeTypeAnnotations`). */
	public function shareAnnotationValues(parent:ExpressionTyper):Void
		typedAnnotationValues = parent.typedAnnotationValues;

	/** Type-checks declared annotations on struct declarations and stored fields and records their constant values. */
	public function prepareNativeTypeAnnotations(program:AstProgram,
			?semantic:compiler.semantic.SemanticProgram):Void
		ExpressionNativeDescriptorTyper.prepareNativeTypeAnnotations(this, program, semantic);

	public function typedMetadata(metadata:Array<AstMetadata>):Array<NativeTypeAnnotationData>
		return ExpressionNativeDescriptorTyper.typedMetadata(this, metadata);

	/** Whether the capture `field` of the lambda `scope` is in is kept in a cell, so it can be written. */
	public static function isCellCapture(scope:Scope, field:String):Bool {
		var binding = scope.captureBinding(field);
		return binding != null && scope.isCellCaptured(binding);
	}

	/** `0...held.length`, the indices of the array or span a loop holds. */
	public static function indexRange(held:TemporaryLocal, span:SourceSpan):AstExpression
		return ExpressionLiteralTyper.indexRange(held, span);

	public function typeArrayComprehensionId(keyName:String, valueName:Null<String>, iterable:AstExpression,
			predicate:Null<AstExpression>, value:AstExpression, flattened:Bool, span:SourceSpan, keySpan:SourceSpan,
			valueSpan:Null<SourceSpan>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId
		return ExpressionLiteralTyper.typeArrayComprehensionId(this, keyName, valueName, iterable, predicate, value,
			flattened, span, keySpan, valueSpan, scope, expectedType);

	public function typeMapComprehensionId(keyName:String, valueName:Null<String>, iterable:AstExpression,
			predicate:Null<AstExpression>, key:AstExpression, value:AstExpression, span:SourceSpan, keySpan:SourceSpan,
			valueSpan:Null<SourceSpan>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId
		return ExpressionLiteralTyper.typeMapComprehensionId(this, keyName, valueName, iterable, predicate, key, value,
			span, keySpan, valueSpan, scope, expectedType);

	function typeIndexOnTypedId(declaredArrayId:TypedExprId, pretypedIndexId:TypedExprId, body:AstBody,
			offsetExprId:AstExprId, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var typedArrayId = BodyTyper.unwrapNullableId(b, declaredArrayId, session.relations);
		session.nullSafety.checkArrayAccessId(b, declaredArrayId, span);
		var accessedId = pretypedIndexId == TypedExprId.NONE ? bodyTyper.abstractIndexCallId(typedArrayId,
			new compiler.syntax.AstExprRef(body, offsetExprId), null, span, scope) : TypedExprId.NONE;
		if (accessedId != TypedExprId.NONE)
			return accessedId;
		var typedIndexId = pretypedIndexId != TypedExprId.NONE ? pretypedIndexId
			: typeColumnarExpressionId(body, offsetExprId, scope);
		var forwardedArray = AbstractForwarding.arrayStorage(session, b.exprTypeAt(typedArrayId), null);
		if (forwardedArray != null)
			typedArrayId = session.representation.boundaryCastId(b, typedArrayId, forwardedArray);
		var forwardedMap = AbstractForwarding.mapStorage(session, b.exprTypeAt(typedArrayId), null);
		if (forwardedMap != null)
			typedArrayId = session.representation.boundaryCastId(b, typedArrayId, forwardedMap);
		return switch b.exprTypeAt(typedArrayId) {
			case TDynamic:
				// `dynamicValue[i]`: read when the program runs, as Haxe/HL reads the array the value holds.
				session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OPS);
				var dynIdxId = bodyTyper.dynamicIndexId(typedIndexId);
				var mark = b.markExprs();
				b.pushExpr(typedArrayId);
				b.pushExpr(dynIdxId);
				var argStart = b.commitExprs(mark);
				b.emitCallIds(StdlibNames.DYNAMIC_OPS_INDEX, argStart, 2, TDynamic, span);
			case TMap(key, value):
				DeclaredConformance.requireMapRuntime(session, key, value, span);
				var typedKeyId = bodyTyper.coerceId(typedIndexId, key, "map key",
					DiagnosticCode.ASSIGNMENT_OR_BINDING, ParameterOf("get", "k"));
				FlowAnalysis.mapReadId(b, scope, typedArrayId, typedKeyId, value, span);
			default:
				typedIndexId = ConversionResolver.plainValueId(typedIndexId, bodyTyper, Index(span));
				var idxType = b.exprTypeAt(typedIndexId);
				if ((switch idxType {
					// A Dynamic index (an untyped `cast`) unifies with Int, as in Haxe.
					case TNever | TDynamic: true;
					case TAbstract(_, _, _): session.relations.isAssignable(idxType, TInt);
					default: false;
				})) typedIndexId = bodyTyper.coerceId(typedIndexId, TInt, "array index",
					DiagnosticCode.INDEX_OR_ITERATION);
				if ((switch (b.exprTypeAt(typedIndexId)) {
					case TInt: false;
					default: true;
				})) fail(DiagnosticCode.INDEX_OR_ITERATION, "Array index must be Int",
					b.exprSpanAt(typedIndexId));
				var element = bodyTyper.arrayElementType(b.exprTypeAt(typedArrayId), span);
				FlowAnalysis.refinedAccessId(b, scope, b.emitIndexIds(typedArrayId, typedIndexId, element, span));
		};
	}

	/** A switch expression whose extractor or structure patterns are rewritten to other syntax, typed as that syntax. */
	function typeRewrittenSwitchExpressionId(expression:AstExpression, cases:Array<AstSwitchExpressionCase>,
			defaultExpression:Null<AstExpression>, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		if (ExtractorPatterns.present(compiler.syntax.SwitchCases.expressionPatterns(cases))) {
			for (capture in ExtractorPatterns.captures(compiler.syntax.SwitchCases.expressionPatterns(cases)))
				bodyTyper.rejectMatchPatternVariable(capture);
			return bodyTyper.typeExpressionId(ExtractorPatterns.rewriteExpression(expression,
				compiler.syntax.SwitchCases.expressionPerPattern(cases), defaultExpression,
				span, session.currentContext.temporaries),
				scope, expectedType);
		}
		if (StructurePatterns.present(compiler.syntax.SwitchCases.expressionPatterns(cases))) {
			var rewrite = StructurePatterns.rewriteExpression(expression,
				compiler.syntax.SwitchCases.expressionPerPattern(cases), defaultExpression, span,
				session.currentContext.temporaries);
			var typedId:TypedExprId;
			bodyTyper.enterStructureSwitch(span, rewrite.columns);
			try
				typedId = bodyTyper.typeExpressionId(rewrite.rewritten, scope, expectedType)
			catch (error:Exception) {
				bodyTyper.leaveStructureSwitch();
				throw error;
			}
			bodyTyper.leaveStructureSwitch();
			return typedId;
		}
		throw new InternalError("A switch expression has no patterns to rewrite", span);
	}

	/**
	 * The switch expression `id` of `body`. Its subject, guards, results and default are typed from their columns; its
	 * patterns are read as syntax, as `SwitchCaseTyper` matches them, and a switch whose patterns are rewritten (extractors,
	 * structures) is typed as the syntax it is rewritten to.
	 */
	function typeSwitchExpressionId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder,
			span = body.exprSpanAt(id),
			subjectId:AstExprId = body.exprArg0At(id),
			defaultId:AstExprId = body.exprArg1At(id),
			meta = body.exprAuxAt(id),
			rows:Array<compiler.syntax.AstBody.AstBodySwitchExprCase> = [];
		var coldData = body.cold;
		var table = coldData == null ? null : coldData.switchExprCases;
		if (meta >= 0 && table != null)
			for (index in 0...body.poolAt(meta + 1))
				rows.push(table[body.poolAt(meta) + index]);
		var patterns = [for (row in rows) body.decodeExpressions(row.patternsStart, row.patternsCount)],
			allPatterns = [for (casePatterns in patterns) for (pattern in casePatterns) pattern];
		if (ExtractorPatterns.present(allPatterns) || StructurePatterns.present(allPatterns))
			return switch body.decodeExpression(id) {
				case SwitchExpression(subject, cases, defaultExpression, _):
					typeRewrittenSwitchExpressionId(subject, cases, defaultExpression, span, scope, expectedType);
				default: throw new InternalError("A switch expression row decodes to another form", span);
			};
		var tupleElements = body.exprKindAt(subjectId) == KArrayLiteral
			? TupleSwitch.subjectElements(body.decodeExpression(subjectId)) : null,
			typedSubjectId = tupleElements == null ? bodyTyper.typeColumnarExpressionId(body, subjectId,
				scope) : TupleSwitch.typeSubjectId(bodyTyper, tupleElements, span, scope),
			typedSubjectType = b.exprTypeAt(typedSubjectId),
			tupleTypes = TupleSwitch.elementTypesId(b, typedSubjectId),
			constantType = bodyTyper.switchConstantType(typedSubjectType);
		var wholeValue = false;
		if (tupleTypes == null && constantType == null && !isArraySwitchable(typedSubjectType)
			&& !BodyTyper.isEnum(typedSubjectType)) {
			if (!TupleSwitch.wholeValueCases(allPatterns))
				fail(DiagnosticCode.PATTERN_OR_DEFER, "Switch requires an Int, String, Bool, array, or enum value",
					b.exprSpanAt(typedSubjectId));
			typedSubjectId = TupleSwitch.wholeValueId(b, typedSubjectId);
			typedSubjectType = b.exprTypeAt(typedSubjectId);
			wholeValue = true;
			tupleTypes = TupleSwitch.elementTypesId(b, typedSubjectId);
			patterns = [
				for (casePatterns in patterns) [for (pattern in casePatterns) TupleSwitch.wholeValuePattern(pattern)]
			];
		}
		var typedCases:Array<{arms:Array<SwitchArmId>, resultId:TypedExprId}> = [],
			deferredCaseResults:Map<Int, {id:AstExprId, scope:Scope}> = [],
			deferredDefault:Null<{id:AstExprId, scope:Scope}> = null,
			seenCases:Map<String, Bool> = [],
			resultType = expectedType,
			defaultScope = Scope.open(scope),
			typedDefaultId:TypedExprId = TypedExprId.NONE;
		if (defaultId != AstExprId.NONE) {
			if (expectedType == null && isEmptyArrayLiteral(body, defaultId))
				deferredDefault = {id: defaultId, scope: defaultScope};
			else
				typedDefaultId = bodyTyper.typeColumnarExpressionId(body, defaultId, defaultScope, expectedType);
		}
		var caseScopes:Array<Scope> = [];
		// The one result typed so far that has a type, by whose views the next can share one with it.
		var firstResultId:TypedExprId = TypedExprId.NONE;
		if (expectedType == null && typedDefaultId != TypedExprId.NONE && !b.exprTypeAt(typedDefaultId).match(TNever)) {
			resultType = b.exprTypeAt(typedDefaultId);
			firstResultId = typedDefaultId;
		}
		var armsHoldNull = defaultId != AstExprId.NONE && containsNullLiteralColumnar(body, defaultId);
		for (row in rows)
			armsHoldNull = armsHoldNull || containsNullLiteralColumnar(body, row.resultExpr);
		var caseTyper = new SwitchCaseTyper(bodyTyper);
		for (rowIndex in 0...rows.length) {
			var row = rows[rowIndex], caseSpan = body.extraSpanAt(row.span);
			var caseScope = Scope.open(scope),
				matches = caseTyper.typePatterns(patterns[rowIndex], caseSpan, typedSubjectId, tupleTypes,
					constantType, scope, caseScope, row.guardExpr != AstExprId.NONE, seenCases);
			var typedGuardId:TypedExprId = TypedExprId.NONE;
			if (row.guardExpr != AstExprId.NONE) {
				typedGuardId = bodyTyper.coerceId(bodyTyper.typeColumnarExpressionId(body, row.guardExpr, caseScope),
					TBool, "switch guard", DiagnosticCode.TYPE_CONSTRAINT, Condition("if"));
				caseScope = FlowAnalysis.narrowedScopeId(caseScope, b, typedGuardId, true, session);
			}
			var caseIndex = typedCases.length,
				typedResultId:TypedExprId;
			caseScopes.push(caseScope);
			var armContext = expectedType == null ? siblingContext(resultType, armsHoldNull) : expectedType;
			if (armContext == null && isEmptyArrayLiteral(body, row.resultExpr)) {
				deferredCaseResults.set(caseIndex, {id: row.resultExpr, scope: caseScope});
				typedResultId = b.emitUnreachable(TNever, caseSpan);
			} else
				typedResultId = bodyTyper.typeColumnarExpressionId(body, row.resultExpr, caseScope, armContext);
			var typedResultType = b.exprTypeAt(typedResultId);
			if (expectedType == null && !typedResultType.match(TNever)) {
				var joined = resultType == null ? typedResultType : commonResultType(resultType, typedResultId,
					firstResultId);
				if (joined == null)
					fail(DiagnosticCode.TYPE_CONSTRAINT, "Switch branches must have matching types", caseSpan);
				firstResultId = resultType == null ? typedResultId : TypedExprId.NONE;
				resultType = joined;
			}
			typedCases.push({
				arms: [for (match in matches) SwitchCaseTyper.arm(match, typedGuardId)],
				resultId: typedResultId
			});
		}
		if (typedDefaultId != TypedExprId.NONE && expectedType == null && !b.exprTypeAt(typedDefaultId).match(TNever)) {
			var joined = resultType == null ? b.exprTypeAt(typedDefaultId) : commonResultType(resultType,
				typedDefaultId);
			if (joined == null)
				fail(DiagnosticCode.TYPE_CONSTRAINT, "Switch branches must have matching types", span);
			resultType = joined;
		}
		// Every branch leaves, as both of a conditional's may, unless one is an empty array still waiting for a type.
		if (resultType == null && (typedCases.length > 0 || typedDefaultId != TypedExprId.NONE)
			&& !deferredCaseResults.keys().hasNext() && deferredDefault == null)
			resultType = TNever;
		if (resultType == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
				"Switch expression has no result branches", span));
		var resolvedResultType:CompilerType = resultType;
		typedCases = [for (index in 0...typedCases.length) {
			var switchCase = typedCases[index],
				deferred = deferredCaseResults.get(index),
				resId = deferred == null ? switchCase.resultId : bodyTyper.typeColumnarExpressionId(body, deferred.id,
					deferred.scope, resolvedResultType);
			{
				arms: switchCase.arms,
				resultId: branchResultId(resId, resolvedResultType, "switch branch")
			};
		}];
		if (deferredDefault != null)
			typedDefaultId = bodyTyper.typeColumnarExpressionId(body, deferredDefault.id, deferredDefault.scope,
				resolvedResultType);
		if (typedDefaultId == TypedExprId.NONE && !seenCases.exists("$catchall")) {
			typedDefaultId = exhaustiveEnumAbstractDefaultId(typedSubjectType, seenCases, span);
			var nullArm = typedDefaultId == TypedExprId.NONE ? null : SwitchNullCoverage.nullAccessArmId(b,
				typedSubjectType, seenCases, span);
			if (nullArm != null) {
				typedCases.push({
					arms: [nullArm],
					resultId: branchResultId(b.emitThrowExprId(SwitchNullCoverage.nullAccessId(b, span), span),
						resolvedResultType, "switch branch")
				});
				caseScopes.push(Scope.open(scope));
			}
		}
		if (typedDefaultId != TypedExprId.NONE)
			typedDefaultId = branchResultId(typedDefaultId, resolvedResultType, "switch branch");
		if (tupleTypes != null) {
			var unmatched = typedDefaultId != TypedExprId.NONE ? null : TupleSwitch.unmatched(session, bodyTyper,
				tupleTypes, [for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
			if (unmatched == null && typedDefaultId == TypedExprId.NONE)
				unmatched = SwitchNullCoverage.tupleWitness(session, bodyTyper, tupleTypes,
					[for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
			if (unmatched != null)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
					TupleSwitch.missingCases(unmatched, bodyTyper.structureSwitchColumns(span), wholeValue),
					span);
		} else if (typedDefaultId == TypedExprId.NONE && !seenCases.exists("$catchall")) {
			if (isBoolSwitch(typedSubjectType)) {
				var missing = [for (value in ["true", "false"]) if (!seenCases.exists('bool:$value')) value];
				if (missing.length > 0)
					fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Bool switch is missing cases: ${missing.join(", ")}',
						span);
			} else if (!BodyTyper.isEnum(typedSubjectType))
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, "Switch expression requires a default branch", span);
		}
		if (BodyTyper.isEnum(typedSubjectType) && typedDefaultId == TypedExprId.NONE
			&& !seenCases.exists("$catchall")) {
			var resolvedEnumId = BodyTyper.enumId(typedSubjectType),
				missing:Array<String> = [],
				coverageCases:Array<SwitchCoverageCaseId> =
					[for (switchCase in typedCases) for (arm in switchCase.arms)
					{
						constructorIndex: arm.constructorIndex,
						subjectBinding: arm.subjectBinding,
						isCatchAll: arm.isCatchAll,
						guarded: arm.guardId != TypedExprId.NONE,
						predicates: arm.predicates
					}];
			if (resolvedEnumId != null && session.enumDecls.existsById(resolvedEnumId.symbol)) {
				var resolvedEnumName = resolvedEnumId.name,
					enumDecl = session.enumDecls.getById(resolvedEnumId.symbol);
				for (index in 0...enumDecl.cases.length)
					if (!seenCases.exists('enum:$resolvedEnumName:$index')
						&& !bodyTyper.enumCaseCoveredId(b, typedSubjectType, index, coverageCases))
						missing.push(enumDecl.cases[index].name);
			}
			if (missing.length == 0) {
				var nullWitness = SwitchNullCoverage.witness(session, bodyTyper, typedSubjectType,
					[for (typedCase in typedCases) for (arm in typedCase.arms) arm]);
				if (nullWitness != null)
					missing.push(nullWitness);
			}
			if (missing.length > 0)
				fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN, 'Enum switch is missing cases: ${missing.join(", ")}',
					span);
		}
		var paths = caseScopes.copy(),
			pathTypes = [for (switchCase in typedCases) b.exprTypeAt(switchCase.resultId)];
		if (typedDefaultId != TypedExprId.NONE) {
			paths.push(defaultScope);
			pathTypes.push(b.exprTypeAt(typedDefaultId));
		}
		scope.join(continuingPaths(paths, pathTypes));
		var builtCases = [for (switchCase in typedCases) b.emitSwitchExprCaseIds(switchCase.arms, switchCase.resultId)];
		return b.emitSwitchExprId(typedSubjectId, builtCases, typedDefaultId, resolvedResultType, span);
	}

	/** The branch scopes control can leave normally: those whose value is not Never (a throw, a return, a break). */
	static function continuingPaths(scopes:Array<Scope>, types:Array<CompilerType>):Array<Scope>
		return [for (index in 0...scopes.length)
			if (!(switch (types[index]) {
				case TNever: true;
				default: false;
			})) scopes[index]];

	static function isEmptyArrayLiteral(body:AstBody, id:AstExprId):Bool
		return body.exprKindAt(id) == KArrayLiteral && body.exprArg1At(id) == 0;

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

	/** Give each null-producing arm a concrete type without discarding its evaluation. */
	function coerceCastNullId(valueId:TypedExprId, expected:CompilerType):TypedExprId {
		var b = bodyTyper.activeBuilder;
		return switch b.exprKindAt(valueId) {
			case KBlockExpression:
				b.emitBlockExpr(b.exprArg0At(valueId), b.exprArg1At(valueId),
					coerceCastNullId(b.exprAuxAt(valueId), expected), expected, b.exprSpanAt(valueId));
			case KConditional:
				b.emitConditional(b.exprArg0At(valueId), coerceCastNullId(b.exprArg1At(valueId), expected),
					coerceCastNullId(b.exprAuxAt(valueId), expected), expected, b.exprSpanAt(valueId));
			case KSwitchExpression:
				b.emitMappedSwitchExprId(valueId, expected, resultId -> coerceCastNullId(resultId, expected));
			default:
				bodyTyper.coerceId(valueId, expected, "cast", DiagnosticCode.TYPE_CONSTRAINT);
		};
	}

	/**
	 * `try value` with no `catch` (`Propagate`): the `Ok` value of the `Result` `value`, or, for an `Err`, a return of that
	 * error from the enclosing function, whose result is a `Result` with the same error type (`propagatedResult`). The value
	 * is held once and its case tested, so no name is looked up: a module's own `Ok` or `Result` cannot be picked instead.
	 */
	function propagateId(value:AstExpression, span:SourceSpan, scope:Scope, ?expectedType:CompilerType):TypedExprId {
		var b = bodyTyper.activeBuilder,
			heldId = bodyTyper.typeExpressionId(value, scope, propagatedExpectation(expectedType, span)),
			heldRawType = b.exprTypeAt(heldId),
			heldType = compiler.types.Monomorphs.follow(heldRawType);
		var error = switch heldType {
			case TInstance(NominalKind.Enum, name, [_, error]) if (name == DeclarationId.RESULT): error;
			default:
				throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
					'"try" without "catch" takes a Result, got ${MissingMember.haxeType(heldRawType)}', span));
		};
		var resultType = propagatedResult(error, span),
			declaration = session.enumDecls.getById(DeclarationId.RESULT.symbol);
		if (declaration == null)
			fail(DiagnosticCode.TYPE_CONSTRAINT, 'Cannot resolve enum "${StdlibNames.displayName(StdlibNames.RESULT)}"',
				span);
		var temporary = session.numberedTemporary("__haxeon_try"),
			binding = Scope.open(scope).define(temporary.name, heldType, span, true, null, false, null,
				temporary);
		bodyTyper.bindCell(binding, heldType);
		var localId = b.emitLocal(binding.local, heldType, span),
			representation = session.representation;
		function payload(name:String):{index:Int, valueId:TypedExprId} {
			var index = 0;
			while (declaration.cases[index].name != name)
				index++;
			var parameter = declaration.cases[index].params[0],
				storage = representation.enumStorageType(declaration.typeParameters, parameter, heldType);
			return {
				index: index,
				valueId: representation.boundaryCastId(b, b.emitEnumFieldId(localId, index, 0, storage, span),
					representation.enumParameterType(declaration.typeParameters, parameter, heldType))
			};
		}
		var ok = payload("Ok"),
			err = payload("Err"),
			errPayloadId = representation.boundaryCastId(b, err.valueId,
				representation.enumStorageType(declaration.typeParameters, declaration.cases[err.index].params[0],
				resultType)),
			errArgMark = b.markExprs();
		b.pushExpr(errPayloadId);
		var returnedId = b.emitEnumConstructIds(StdlibNames.RESULT, err.index, b.commitExprs(errArgMark), 1,
			resultType, span),
			failedId = b.emitBinary(KEqual, b.emitEnumIndexId(localId, span),
				b.emitIntLiteral(err.index, TInt, span), TBool, span),
			stmtMark = b.markStmts();
		b.pushStmt(b.emitVarId(binding.local, heldId, span));
		b.pushStmt(b.emitIfSingle(failedId, b.emitReturnId(returnedId, span), span));
		return b.emitBlockSince(stmtMark, ok.valueId, b.exprTypeAt(ok.valueId), span);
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
				throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
					'Cannot infer the result of a function that uses "try"; declare it as a Result', span));
			var valueType:CompilerType = value;
			var result = TInstance(NominalKind.Enum, DeclarationId.of(StdlibNames.RESULT), [valueType, error]);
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

	/** Whether a place stored as `type` holds its number boxed, so that `++` and `--` read and write it as `target = target + 1`. */
	public static function storesOtherThanNumber(type:CompilerType):Bool
		return ExpressionOperatorTyper.storesOtherThanNumber(type);

	/** A `Null<Int>` or `Null<Float>`, which `++` and `--` treat as the number, null as 0, as Haxe does. */
	public static function isNullableNumber(type:CompilerType):Bool
		return ExpressionOperatorTyper.isNullableNumber(type);

	/**
	 * The type a value of `type` and the value `id` share, as branches or elements do, through a view of the value where the type
	 * it reads as has none (`TypedBodyBuilder.exprViewsAt`); `firstId` is the value of `type`, when `type` is of one alone.
	 */
	function commonResultType(type:CompilerType, id:TypedExprId,
			firstId:TypedExprId = TypedExprId.NONE):Null<CompilerType> {
		var b = bodyTyper.activeBuilder,
			other = b.exprTypeAt(id),
			common = commonConditionalType(type, other);
		if (common != null)
			return common;
		var firstViews = firstId == TypedExprId.NONE ? null : b.exprViewsAt(firstId),
			views = b.exprViewsAt(id),
			lefts = firstViews == null ? [type] : [type].concat(firstViews),
			rights = views == null ? [other] : [other].concat(views);
		for (left in lefts)
			for (right in rights) {
				common = commonConditionalType(left, right);
				if (common != null)
					return common;
			}
		return null;
	}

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
		// A null beside a Void branch gives nothing either way, as `value?.voidMethod()` does when `value` is null: the
		// conditional is Void.
		switch left {
			case TNull:
				return (switch (right) {
					case TVoid: true;
					default: false;
				}) ? TVoid : (isNullable(right) ? right : CompilerTypes.nullable(right));
			case TNullable(inner) if (sameType(inner, right)):
				return left;
			default:
		}
		switch right {
			case TNull:
				return (switch (left) {
					case TVoid: true;
					default: false;
				}) ? TVoid : (isNullable(left) ? left : CompilerTypes.nullable(left));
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
		switch [left, right] {
			case [TNullable(l), TNullable(r)]:
				var inner = commonConditionalType(l, r);
				if (inner != null)
					return isNullable(inner) ? inner : CompilerTypes.nullable(inner);
			case [TNullable(l), _]:
				var inner = commonConditionalType(l, right);
				if (inner != null)
					return isNullable(inner) ? inner : CompilerTypes.nullable(inner);
			case [_, TNullable(r)]:
				var inner = commonConditionalType(left, r);
				if (inner != null)
					return isNullable(inner) ? inner : CompilerTypes.nullable(inner);
			default:
		}
		return null;
	}

	/**
	 * A switch expression over a closed enum abstract must cover every declared value, as one over an enum covers every
	 * constructor. Its implicit default throws: a value outside the declared set, such as a native code newer than the
	 * binding, fails at the switch instead of reaching an arm that does not belong to it.
	 */
	function exhaustiveEnumAbstractDefaultId(subject:CompilerType, seenCases:Map<String, Bool>,
			span:SourceSpan):TypedExprId {
		var values = bodyTyper.closedEnumAbstractValues(subject);
		if (values == null)
			return TypedExprId.NONE;
		var missing = [for (value in values) if (value.key != "null" && !seenCases.exists(value.key)) value.name];
		if (missing.length > 0)
			fail(DiagnosticCode.COVERAGE_THROW_OR_EXTERN,
				bodyTyper.missingEnumAbstractValues(subject, missing), span);
		return bodyTyper.activeBuilder.emitThrowExprId(bodyTyper.unmatchedValueId(subject, span), span);
	}

	/** Compare already-typed fields with the same operator resolution as a source-level `==`, emitting onto `bodyTyper.activeBuilder`. */
	public function compareKnownValuesId(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan):TypedExprId
		return ExpressionOperatorTyper.compareKnownValuesId(this, leftId, rightId, span);

	/** `leftId == rightId`, one of them null, as the elaboration pass makes it for a type parameter's value at its representation. */
	public function nullComparisonId(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan):TypedExprId
		return ExpressionOperatorTyper.nullComparisonId(this, leftId, rightId, span);

	public function elaborateNumericBinaryId(op:Int, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):TypedExprId
		return ExpressionOperatorTyper.elaborateNumericBinaryId(this, op, leftId, rightId, span);

	public function elaborateNumericUnaryId(op:Int, valueId:TypedExprId, span:SourceSpan):TypedExprId
		return ExpressionOperatorTyper.elaborateNumericUnaryId(this, op, valueId, span);

	public function elaborateNumericIntLiteralId(value:Int, target:CompilerType,
			span:SourceSpan):TypedExprId
		return ExpressionOperatorTyper.elaborateNumericIntLiteralId(this, value, target, span);

	public function elaborateNumericFloatLiteralId(value:Float, target:CompilerType,
			span:SourceSpan):TypedExprId
		return ExpressionOperatorTyper.elaborateNumericFloatLiteralId(this, value, target, span);

	public function isNumeric(type:CompilerType):Bool
		return ExpressionOperatorTyper.isNumeric(this, type);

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

	public static function anonymousField(fields:Null<Array<AnonymousField>>, name:String):Null<AnonymousField> {
		if (fields != null)
			for (field in fields)
				if (field.name == name)
					return field;
		return null;
	}

	static function isNullable(type:CompilerType):Bool
		return switch type {
			case TNullable(_): true;
			default: false;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
