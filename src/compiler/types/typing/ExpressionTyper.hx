package compiler.types.typing;

import compiler.types.CompilerTypes;
import compiler.syntax.AstExprList;
import compiler.types.DeclarationIndex.DeclarationId;
import compiler.core.DiagnosticCode;
import compiler.types.typing.NullSafety.NullSafetyUse;
import compiler.core.InternalError;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Source.SourceSpan;
import compiler.doc.DeclarationComments;
import compiler.doc.Documentation;
import compiler.ffi.hxi.HxiAbi;
import compiler.ffi.NativeLayout;
import compiler.semantic.SemanticSignature;
import compiler.types.NativeTypeDescriptor;
import compiler.types.typing.generators.TypeInfoGenerator;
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
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedExprKind;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedAst.TypedExpressionKind;
import compiler.types.typing.switches.SwitchTypingRules.SwitchArmId;
import compiler.types.typing.switches.SwitchTypingRules.SwitchCoverageCaseId;
import compiler.types.Type.CompilerType;
import compiler.types.TypeRelations.ConversionPlan;
import compiler.types.TypeRelations;
import compiler.types.IterationProtocol;
import compiler.types.StructProperties;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.Scope.LocalBinding;
import compiler.core.StdlibNames;
import compiler.types.typing.calls.CallResolver;
import compiler.types.typing.calls.BuiltinMethodCalls;
import compiler.types.typing.switches.SwitchCaseTyper;
import compiler.types.typing.generators.ValueEqualityGenerator;
import compiler.types.typing.generators.WireCodecGenerator;
import compiler.types.typing.switches.ExtractorPatterns;
import compiler.types.typing.keypaths.KeyPathTyping;
import compiler.types.typing.switches.SwitchNullCoverage;
import compiler.types.typing.switches.TupleSwitch;
import compiler.types.typing.calls.RestArguments;
import compiler.types.typing.calls.VoidArguments;
import compiler.types.typing.enums.EnumEqualityGenerator;
import compiler.types.typing.switches.StructurePatterns;

/** Dispatches source expressions and owns their expression-specific typing rules. */
class ExpressionTyper {
	final session:TypingSession;
	final conversionResolver:ConversionResolver;
	final callResolver:CallResolver;
	final closureTyper:ClosureTyper;
	final anonymousTypeRegistry:AnonymousTypeRegistry;
	final bodyTyper:BodyTyping;
	var typedAnnotationValues:Map<String, Array<NativeTypeAnnotationData>> = [];
	var declarationComments:Null<DeclarationComments> = null;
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
				} catch (error:haxe.Exception) {
					softConditionalExpected = false;
					session.currentContext.scopeMetadata(meta, -1);
					throw error;
				}
				session.currentContext.scopeMetadata(meta, -1);
				value;
			case KIntegerLiteral:
				emitIntLiteralId(body.exprArg0At(id), expectedType, span);
			case KFloatLiteral:
				emitFloatLiteralId(body.floats[body.exprArg0At(id)], expectedType, span);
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
				typeColumnarArrayLiteralId(body, id, scope, expectedType);
			case KMapLiteral:
				typeColumnarMapLiteralId(body, id, scope, expectedType);
			case KBlockExpression:
				bodyTyper.typeColumnarBlockExpressionId(body, id, scope, expectedType, isSoftExpected);
			case KNew:
				typeColumnarNewId(body, id, scope, expectedType);
			case KClosureCall:
				typeColumnarClosureCallId(body, id, scope, expectedType);
			case KPostfixIncrement:
				typeColumnarPostfixIncrementId(body, id, scope);
			case KHexBitsLiteral:
				emitHexBitsLiteralId(body.exprArg0At(id), expectedType, span);
			case KInt64Literal:
				emitInt64LiteralId(body.exprArg0At(id), body.exprArg1At(id), expectedType, span);
			case KNewArray:
				finishNewArrayId(typeColumnarExpressionId(body, body.exprArg1At(id), scope),
					body.typeAt(body.exprArg0At(id)), span);
			case KNewMap:
				emitNewMapId(body.typeAt(body.exprArg0At(id)), body.typeAt(body.exprArg1At(id)), span);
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
				finishNotId(typeColumnarExpressionId(body, body.exprArg0At(id), scope), span, scope);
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
				} else if (negateExpected != null && isSizedInteger(negateExpected)
					&& (body.exprKindAt(innerId) == KIntegerLiteral || body.exprKindAt(innerId) == KHexBitsLiteral)) {
					var number = body.exprArg0At(innerId);
					requireFits(-number, negateExpected, span);
					b.emitIntLiteral(-number, negateExpected, span);
				} else
					finishNegateId(typeColumnarExpressionId(body, innerId, scope,
						negateExpectedType(negateExpected)), span, scope);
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
					lId = typeColumnarExpressionId(body, leftId, scope, takesHexValue(b.exprTypeAt(rId)));
				} else {
					lId = typeColumnarExpressionId(body, leftId, scope);
					var rightExpected = againstLeft ? b.exprTypeAt(lId)
						: (body.exprKindAt(rightId) == KHexBitsLiteral ? takesHexValue(b.exprTypeAt(lId)) : null);
					rId = typeColumnarExpressionId(body, rightId, scope, rightExpected);
				}
				switch kind {
					case KAdd: finishFastBinaryId(lId, rId, scope, KAdd, span, expectedType);
					case KSub: finishFastBinaryId(lId, rId, scope, KSub, span, expectedType);
					case KMul: finishFastBinaryId(lId, rId, scope, KMul, span, expectedType);
					case KDiv: finishFastDivId(lId, rId, scope, span, expectedType);
					case KMod: finishFastBinaryId(lId, rId, scope, KMod, span, expectedType);
					case KBitAnd: finishFastBitwiseId(lId, rId, scope, 0, KBitAnd, span);
					case KBitXor: finishFastBitwiseId(lId, rId, scope, 1, KBitXor, span);
					case KBitOr: finishFastBitwiseId(lId, rId, scope, 2, KBitOr, span);
					case KShiftLeft: finishFastBitwiseId(lId, rId, scope, 3, KShiftLeft, span);
					case KShiftRight: finishFastBitwiseId(lId, rId, scope, 4, KShiftRight, span);
					case KUnsignedShiftRight: finishFastBitwiseId(lId, rId, scope, 5, KUnsignedShiftRight, span);
					case KLess: finishFastOrderId(lId, rId, scope, 0, KLess, false, span);
					case KLessEqual: finishFastOrderId(lId, rId, scope, 1, KLessEqual, false, span);
					case KGreater: finishFastOrderId(lId, rId, scope, 0, KLess, true, span);
					case KGreaterEqual: finishFastOrderId(lId, rId, scope, 1, KLessEqual, true, span);
					case KEqual: finishFastEqualityId(lId, rId, scope, false, span);
					case KNotEqual: finishFastEqualityId(lId, rId, scope, true, span);
					default: throw new InternalError("Unexpected binary kind");
				}
			case KTextOf:
				var vId = typeColumnarExpressionId(body, body.exprArg0At(id), scope, TDynamic);
				if (b.exprTypeAt(vId).match(TString))
					vId;
				else
					StringConversion.convertId(session, vId, bodyTyper, scope);
			case KObjectLiteral:
				typeColumnarObjectLiteralId(body, id, scope, expectedType);
			case KObjectInitializer:
				typeColumnarObjectInitializerId(body, id, scope, expectedType);
			case KRecordUpdate:
				typeColumnarRecordUpdateId(body, id, scope);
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
				var lId = requireBoolOperandId(typeColumnarExpressionId(body, body.exprArg0At(id), scope), span);
				var rightScope = FlowAnalysis.narrowedScopeId(scope, b, lId, isAnd, session);
				var effects = rightScope.trackInvalidations();
				var rId = requireBoolOperandId(typeColumnarExpressionId(body, body.exprArg1At(id), rightScope), span);
				var joined = logicalJoinId(lId, rId, scope, rightScope, isAnd, span);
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

	/**
	 * Whether the object literal at `id` fits `type`, the structure joined from the array elements or the branch before it (any other
	 * expression fits): the same fields, an optional one of `type` left out, a nested literal fitting its field's type. A literal that
	 * fits is typed against `type`; one that does not is typed alone, and the join takes the fields both have, as Haxe's `unify_min`
	 * does for `[{a: 1}, {a: 2, b: 3}]` (STRUCTURE_VALUES.md, slice 4).
	 */
	static function objectLiteralFits(body:AstBody, id:AstExprId, type:Null<CompilerType>):Bool {
		if (type == null || body.exprKindAt(id) != KObjectLiteral)
			return true;
		var fields = anonymousFields(switch compiler.types.Monomorphs.follow(type) {
			case TNullable(element): compiler.types.Monomorphs.follow(element);
			case other: other;
		});
		if (fields == null)
			return true;
		var start = body.exprArg0At(id), count = body.exprArg1At(id), required = 0;
		for (index in 0...count) {
			var field = anonymousField(fields, body.strings[body.poolAt(start + index * 3)]);
			if (field == null || !objectLiteralFits(body, body.poolAt(start + index * 3 + 1), field.type))
				return false;
			if (!field.optional)
				required++;
		}
		for (field in fields)
			if (!field.optional)
				required--;
		return required == 0;
	}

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
		var vId = typeColumnarExpressionId(body, valExprId, scope,
			target == null || isSizedInteger(targetType) ? null : targetType);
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
		if (contextualType == null && isEmptyLiteralColumnar(body, trueExprId)) {
			earlyFalseId = typeColumnarExpressionId(body, falseExprId, falseScope);
			var eft = b.exprTypeAt(earlyFalseId);
			if (!eft.match(TNull) && !eft.match(TNever))
				contextualType = eft;
		}
		if (hardExpected == null && !objectLiteralFits(body, trueExprId, contextualType))
			contextualType = null;
		if (hardExpected == null && contextualType != null)
			softConditionalExpected = true;
		var trueId = typeColumnarExpressionId(body, trueExprId, trueScope, contextualType),
			trueType = b.exprTypeAt(trueId),
			falseHasNull = containsNullLiteralColumnar(body, falseExprId),
			branchExpected = (hardExpected == null && !trueType.match(TNull) && !trueType.match(TNever)
				&& objectLiteralFits(body, falseExprId, trueType))
				? (falseHasNull ? CompilerTypes.nullable(trueType) : trueType) : (hardExpected != null ? hardExpected
				: (objectLiteralFits(body, falseExprId, expectedType) ? expectedType : null));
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

	function typeColumnarArrayLiteralId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var startSrc = body.exprArg0At(id), countSrc = body.exprArg1At(id), span = body.exprSpanAt(id);
		if (expectedType == null && countSrc == 0 && session.currentContext.asyncResultArrayType != null) {
			var reason = span.generatedReason;
			if (reason != null && StringTools.startsWith(reason, "async:resultSlot:"))
				expectedType = session.currentContext.asyncResultArrayType;
		}
		var expectedMap = mapExpectation(expectedType);
		if (countSrc == 0 && expectedMap != null) {
			DeclaredConformance.requireMapRuntime(session, expectedMap.key, expectedMap.value, span);
			return b.emitMapLiteralIds(0, 0, CompilerTypes.map(expectedMap.key, expectedMap.value), span);
		}
		// In a Dynamic context the literal is an Array<Dynamic>, its elements typed as Dynamic, as Haxe types it: on HashLink
		// `var a:Dynamic = [1, 2]` holds Dynamic elements, so `a[4] = 5` leaves nulls and `a[0] = "x"` stores a String.
		var dynamicContext = isDynamicExpectation(expectedType);
		var expectedElement = dynamicContext ? null : arrayElementExpectation(expectedType);
		if (countSrc == 0 && expectedElement == null) {
			// Its element type is a type variable, which the first use that fixes it fills (`Monomorphs`).
			if (!dynamicContext)
				expectedElement = session.monomorphs.create("the element type of this empty array", span);
			if (!dynamicContext && expectedElement == null)
				fail(DiagnosticCode.TYPE_CONSTRAINT, "Empty array literal requires an expected element type", span);
			if (expectedElement == null)
				expectedElement = TDynamic;
		}
		var elementType:Null<CompilerType> = dynamicContext ? TDynamic : expectedElement;
		var mark = b.markExprs();
		for (i in 0...countSrc) {
			var elemExpected = (elementType != null && elementType.match(TNull)) ? null : elementType,
				elemSrc:AstExprId = body.poolAt(startSrc + i);
			if (expectedElement == null && !objectLiteralFits(body, elemSrc, elemExpected))
				elemExpected = null;
			var vId = typeColumnarExpressionId(body, elemSrc, scope, elemExpected);
			if (expectedElement == null && !dynamicContext) {
				var joined = elementType == null ? b.exprTypeAt(vId) : commonResultType(elementType, vId,
					i == 1 ? b.exprStack[mark] : TypedExprId.NONE);
				if (joined == null) {
					b.exprStack.truncate(mark);
					fail(DiagnosticCode.TYPE_CONSTRAINT,
						"Array elements have incompatible types; use Array<Dynamic> for a mixed-type array",
						b.exprSpanAt(vId));
				}
				elementType = joined;
			}
			b.pushExpr(vId);
		}
		if (elementType == null) {
			b.exprStack.truncate(mark);
			throw new InternalError("Array element type was not resolved");
		}
		// Elements that are all null (`[null]`) are a `Null<?>` whose `?` the first use that fixes it fills, as Haxe types them.
		if (elementType.match(TNull) && !dynamicContext) {
			var variable = session.monomorphs.create("the element type of this array of nulls", span);
			if (variable != null)
				elementType = TNullable(variable);
		}
		// Decide storage before coercing any element: a later Float or nullable value can widen it.
		for (i in mark...b.exprStack.length) {
			var rawId = b.exprStack[i];
			b.exprStack[i] = bodyTyper.coerceId(rawId, elementType, "array element", DiagnosticCode.TYPE_CONSTRAINT,
				ArrayItem);
		}
		var count = b.exprStack.length - mark;
		var start = b.commitExprs(mark);
		return b.emitArrayLiteralIds(start, count, CompilerTypes.array(elementType), span);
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
			if (expectedField != null && StructureProperties.hasAccessor(expectedField)) {
				b.commitExprs(mark);
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING, 'Inconsistent access for field "$fieldName"', fieldSpan);
			}
			var fieldExpected = expectedField != null ? expectedField.type : (objectExpected == null
				&& isDynamicExpectation(expectedType)) ? TDynamic : null;
			var valId = typeColumnarExpressionId(body, body.poolAt(base + 1), scope, fieldExpected);
			if (expectedField != null)
				valId = bodyTyper.coerceId(valId, expectedField.type, 'object field "$fieldName"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(b.exprSpanAt(valId)));
			else if (b.exprTypeAt(valId).match(TNull))
				valId = bodyTyper.coerceId(valId, TDynamic, 'object field "$fieldName"',
					DiagnosticCode.ASSIGNMENT_OR_BINDING);
			else {
				// No conversion copies the value of a field without an expected type, in a record or a Dynamic object.
				valId = ValueCopy.bindId(session, b, valId, b.exprTypeAt(valId));
			}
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
		var startSrc = body.exprArg0At(id), countSrc = body.exprArg1At(id), span = body.exprSpanAt(id);
		var expected = mapExpectation(expectedType),
			keyType = expected == null ? null : expected.key,
			valueType = expected == null ? null : expected.value;
		var mark = b.markExprs();
		for (i in 0...countSrc) {
			var kId = typeColumnarExpressionId(body, body.poolAt(startSrc + i * 3), scope, keyType),
				vId = typeColumnarExpressionId(body, body.poolAt(startSrc + i * 3 + 1), scope, valueType),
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
			throw new CompileError(new Diagnostic(DiagnosticCode.TYPE_CONSTRAINT,
				"An empty map literal requires an expected key and value type", span));
		}
		DeclaredConformance.requireMapRuntime(session, keyType, valueType, span);
		var pairsStart = countSrc == 0 ? 0 : b.commitExprs(mark);
		return b.emitMapLiteralIds(pairsStart, countSrc, CompilerTypes.map(keyType, valueType), span);
	}

	function typeColumnarNewId(body:AstBody, id:AstExprId, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var typeName = body.strings[body.exprArg0At(id)];
		var argStartSrc = body.exprArg1At(id), argCount = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		if (expectedType == null && typeName == StdlibNames.PROMISE
			&& session.currentContext.asyncPromiseType != null) {
			var reason = span.generatedReason;
			if (reason != null && StringTools.startsWith(reason, "async:"))
				expectedType = switch session.currentContext.asyncPromiseType {
					case TInstance(kind, decl, args) if (args.length == 1):
						TInstance(kind, decl, [compiler.types.Monomorphs.follow(args[0])]);
					case other: other;
				};
		}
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

	function typeColumnarPostfixIncrementId(body:AstBody, id:AstExprId, scope:Scope):TypedExprId {
		var targetId:AstExprId = body.exprArg0At(id);
		var delta = body.exprArg1At(id);
		var span = body.exprSpanAt(id);
		var binding = localAtColumnar(body, targetId, scope);
		var fast = finishPostfixLocalId(binding, delta, span, scope);
		if (fast != TypedExprId.NONE)
			return fast;
		return postfixIncrementId(body, targetId, delta, span, scope);
	}

	function finishPostfixLocalId(binding:Null<LocalBinding>, delta:Int, span:SourceSpan, scope:Scope):TypedExprId {
		if (binding != null && !binding.receiver && binding.localFunction == null
			&& (binding.declared.match(TInt) || binding.declared.match(TFloat))
			&& scope.captureBinding(binding.source) == null) {
			scope.invalidateExpressionsForBinding(binding);
			return bodyTyper.activeBuilder.emitPostfixLocalId(binding.local, delta, binding.declared, span);
		}
		return TypedExprId.NONE;
	}

	function logicalNotTypedId(vId:TypedExprId, span:SourceSpan, scope:Scope):TypedExprId {
		var overloaded = callResolver.abstracts.typeAbstractOperator1Id("!", vId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var b = bodyTyper.activeBuilder;
		vId = ConversionResolver.boolValueId(vId, bodyTyper, Operand(span));
		if (!sameType(b.exprTypeAt(vId), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical negation requires Bool", span);
		return b.emitUnary(KNot, vId, TBool, span);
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
		return switch kind {
			case KAdd: arithmeticTypedId(lId, rId, scope, true, span, expected);
			case KSub: arithmeticTypedId(lId, rId, scope, false, span, expected);
			case KMul: numericTypedId(lId, rId, scope, 2, span, expected);
			case KMod: moduloTypedId(lId, rId, scope, span);
			default: throw new InternalError("Unexpected binary kind");
		};
	}

	function finishFastDivId(lId:TypedExprId, rId:TypedExprId, scope:Scope, span:SourceSpan,
			expected:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		if (lt.match(TFloat) && rt.match(TFloat))
			return b.emitBinary(KDiv, lId, rId, TFloat, span);
		if (lt.match(TInt) && rt.match(TInt))
			return b.emitBinary(KDiv, b.emitIntToFloatId(lId, b.exprSpanAt(lId)),
				b.emitIntToFloatId(rId, b.exprSpanAt(rId)), TFloat, span);
		return numericTypedId(lId, rId, scope, 3, span, expected);
	}

	function finishNewArrayId(lenId:TypedExprId, element:AstType, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (!b.exprTypeAt(lenId).match(TInt))
			fail(DiagnosticCode.INDEX_OR_ITERATION, "Array length must be Int", b.exprSpanAt(lenId));
		var loweredElement = bodyTyper.lowerType(element, span);
		if (!(b.exprKindAt(lenId) == KIntLiteral && b.exprArg0At(lenId) == 0))
			callResolver.builtinMethods.checkNewArrayElements(loweredElement, span);
		return b.emitNewArrayId(loweredElement, lenId, CompilerTypes.array(loweredElement), span);
	}

	function emitNewMapId(key:AstType, value:AstType, span:SourceSpan):TypedExprId {
		var loweredKey = bodyTyper.lowerType(key, span),
			loweredValue = bodyTyper.lowerType(value, span);
		DeclaredConformance.requireMapRuntime(session, loweredKey, loweredValue, span);
		return bodyTyper.activeBuilder.emitNewMapId(loweredKey, loweredValue,
			CompilerTypes.map(loweredKey, loweredValue), span);
	}

	function emitLoopJumpId(isBreak:Bool, span:SourceSpan):TypedExprId {
		if (session.currentContext.loopDepth == 0)
			fail(DiagnosticCode.LOOP_CONTROL,
				isBreak ? "break is only valid inside a loop" : "continue is only valid inside a loop", span);
		return isBreak
			? bodyTyper.activeBuilder.emitBreakExprId(span) : bodyTyper.activeBuilder.emitContinueExprId(span);
	}

	function finishNotId(vId:TypedExprId, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (b.exprTypeAt(vId).match(TBool))
			return b.emitUnary(KNot, vId, TBool, span);
		return logicalNotTypedId(vId, span, scope);
	}

	function negateExpectedType(expectedType:Null<CompilerType>):Null<CompilerType>
		return switch expectedType {
			case TInt64, TNativeScalar("f32"): expectedType;
			default: expectedType != null && isSignedTypeParameter(expectedType) ? expectedType : null;
		};

	function finishNegateId(vId:TypedExprId, span:SourceSpan, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var vt = b.exprTypeAt(vId);
		if (vt.match(TInt) || vt.match(TFloat))
			return b.emitUnary(KNegate, vId, vt, span);
		return negateTypedId(vId, span, scope);
	}

	function requireBoolOperandId(rawId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var id = ConversionResolver.boolValueId(rawId, bodyTyper, Operand(span));
		if (!sameType(b.exprTypeAt(id), TBool))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Logical operators require Bool operands", span);
		return id;
	}

	/** `left && right` or `left || right`, the right operand typed in `rightScope`, which `scope` then joins. */
	function logicalJoinId(lId:TypedExprId, rId:TypedExprId, scope:Scope, rightScope:Scope, isAnd:Bool,
			span:SourceSpan):TypedExprId {
		// Control continues either without the right operand (the scope after the left) or after it.
		scope.join([scope, rightScope]);
		return bodyTyper.activeBuilder.emitBinary(isAnd ? KAnd : KOr, lId, rId, TBool, span);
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

	function finishFastBitwiseId(lId:TypedExprId, rId:TypedExprId, scope:Scope, operation:Int, kind:TypedExprKind,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (b.exprTypeAt(lId).match(TInt) && b.exprTypeAt(rId).match(TInt))
			return b.emitBinary(kind, lId, rId, TInt, span);
		return bitwiseTypedId(lId, rId, scope, operation, span);
	}

	function finishFastOrderId(lId:TypedExprId, rId:TypedExprId, scope:Scope, operation:Int, kind:TypedExprKind,
			reversed:Bool, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(lId), rt = b.exprTypeAt(rId);
		if ((lt.match(TInt) && rt.match(TInt)) || (lt.match(TFloat) && rt.match(TFloat)))
			return reversed ? b.emitBinary(kind, rId, lId, TBool, span) : b.emitBinary(kind, lId, rId, TBool, span);
		return comparisonTypedId(lId, rId, scope, operation, span, reversed ? (operation == 0 ? ">" : ">=") : null,
			reversed);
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
		return negated ? notEqualTypedId(lId, rId, scope, span) : comparisonTypedId(lId, rId, scope, 2, span, "==",
			false);
	}

	static function hasRestArg(fn:compiler.syntax.Ast.AstFunction):Bool {
		for (param in fn.arguments)
			if (RestArguments.isRest(param.type))
				return true;
		return false;
	}

	static inline function unwrapLiteralExpected(expectedType:Null<CompilerType>):Null<CompilerType>
		return switch expectedType {
			case TNullable(element = TNativeScalar(_) | TInt64): element;
			default: expectedType;
		};

	function emitIntLiteralId(value:Int, expectedType:Null<CompilerType>, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var litExpected = unwrapLiteralExpected(expectedType);
		if (litExpected != null && isNumericTypeParameter(litExpected)) {
			var mark = b.markExprs();
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericIntLiteral(value, litExpected), argsStart, 0, litExpected, span);
		}
		if (litExpected != null && litExpected.match(TNativeScalar("f32")))
			return b.emitFloatLiteral(value, litExpected, span);
		var type:CompilerType = switch litExpected {
			case TInt64: TInt64;
			case TNativeScalar(name) if (name != "f32"): TNativeScalar(name);
			case _: TInt;
		};
		requireFits(value, type, span);
		return b.emitIntLiteral(value, type, span);
	}

	function emitHexBitsLiteralId(bits:Int, expectedType:Null<CompilerType>, span:SourceSpan):TypedExprId {
		var litExpected = unwrapLiteralExpected(expectedType);
		var wide = litExpected == null ? null : takesHexValue(compiler.types.Monomorphs.follow(litExpected));
		return wide != null ? unsignedHexLiteralId(bits, wide, span) : emitIntLiteralId(bits, litExpected, span);
	}

	function emitInt64LiteralId(high:Int, low:Int, expectedType:Null<CompilerType>, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var litExpected = unwrapLiteralExpected(expectedType);
		if (litExpected == null || litExpected.match(TInt64))
			return b.emitInt64Literal(high, low, TInt64, span);
		return typeInt64LiteralId(high, low, litExpected, span);
	}

	function emitFloatLiteralId(value:Float, expectedType:Null<CompilerType>, span:SourceSpan):TypedExprId {
		var litExpected = unwrapLiteralExpected(expectedType);
		if (litExpected != null && isFloatingTypeParameter(litExpected)) {
			var b = bodyTyper.activeBuilder;
			var mark = b.markExprs();
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericFloatLiteral(value, litExpected), argsStart, 0, litExpected,
				span);
		}
		var type = if (litExpected == null) TFloat else switch litExpected {
			case TNativeScalar("f32"): litExpected;
			case _: TFloat;
		};
		return bodyTyper.activeBuilder.emitFloatLiteral(value, type, span);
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
				return typedValueId(typeArrayComprehensionId(keyName, valueName, iterable, predicate, value, flattened,
					span, keySpan, valueSpan, scope, expectedType));
			case MapComprehension(keyName, valueName, iterable, predicate, key, value, span, keySpan, valueSpan):
				return typedValueId(typeMapComprehensionId(keyName, valueName, iterable, predicate, key, value, span,
					keySpan, valueSpan, scope, expectedType));
			case NativeLayoutQuery(kind, type, field, span):
				return typedValueId(typeNativeLayoutQueryId(kind, type, field, span, scope));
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

	function typeColumnarObjectInitializerId(body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var targetId:AstExprId = body.exprArg0At(id);
		var fieldsStart = body.exprArg1At(id);
		var fieldsCount = body.exprAuxAt(id);
		var span = body.exprSpanAt(id);
		var seen:Map<String, Bool> = [];
		for (i in 0...fieldsCount) {
			var base = fieldsStart + i * 3;
			var name = body.strings[body.poolAt(base)];
			var fieldSpan = body.extraSpanAt(body.poolAt(base + 2));
			if (seen.exists(name))
				fail(DiagnosticCode.DUPLICATE_PARAMETER_OR_FIELD,
					'Duplicate field "$name" in object initializer', fieldSpan);
			seen.set(name, true);
		}
		if (fieldsCount == 0)
			return typeColumnarExpressionId(body, targetId, scope, expectedType);
		// Forward expectedType when constructing the same generic class (`var b:Box<String> = new Box { ... }`),
		// never when expectedType is a base class or interface (where `held` must keep the concrete subclass type).
		var targetExpected:Null<CompilerType> = null;
		if (expectedType != null && body.exprKindAt(targetId) == KNew)
			switch expectedType {
				case TInstance(NominalKind.Class, expectedName, typeArgs)
					if (typeArgs.length > 0 && body.strings[body.exprArg0At(targetId)] == expectedName.name):
					targetExpected = expectedType;
				default:
			}
		var b = bodyTyper.activeBuilder;
		var constructedId = typeColumnarExpressionId(body, targetId, scope, targetExpected);
		var constructedType = b.exprTypeAt(constructedId);
		var held = session.numberedTemporary("__haxeon_init");
		var blockScope = new Scope(scope);
		var binding = blockScope.define(held.name, constructedType, span, true, null, false, null, held);
		var mark = b.markStmts();
		b.pushStmt(b.emitVarId(binding.local, constructedId, span));
		var tempRef = AstExpression.TemporaryVariable(held, span);
		var assignStmts:Array<AstStatement> = [for (i in 0...fieldsCount) {
			var base = fieldsStart + i * 3;
			AstStatement.FieldAssignment(tempRef, body.strings[body.poolAt(base)],
				body.decodeExpression(body.poolAt(base + 1)), body.extraSpanAt(body.poolAt(base + 2)));
		}];
		bodyTyper.typeBuiltStatements(assignStmts, blockScope, session.currentContext.expectedReturnType);
		var count = b.stmtStack.length - mark;
		var start = b.commitStmts(mark);
		var finalType = session.monomorphs.active() && compiler.types.Monomorphs.contains(constructedType)
			? compiler.types.Monomorphs.resolve(constructedType) : constructedType;
		session.enumRepresentations.discover(finalType);
		var resultId = b.emitLocal(binding.local, finalType, span);
		scope.join([blockScope]);
		return b.emitBlockExpr(start, count, resultId, finalType, span);
	}

	/**
	 * `target with { field: value, ... }` (docs/design/RECORD_UPDATES.md): a copy of the struct or anonymous structure `target`
	 * with the named fields replaced. The target is evaluated once and copied, then the values are evaluated as written, so no
	 * value can change what is copied. The copy of a structure is an object literal of its type's fields.
	 */
	function typeColumnarRecordUpdateId(body:AstBody, id:AstExprId, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			span = body.exprSpanAt(id),
			targetId = typeColumnarExpressionId(body, body.exprArg0At(id), scope),
			targetSpan = b.exprSpanAt(targetId);
		if (session.nullSafety.active() && session.nullSafety.isNullableId(b, targetId))
			session.nullSafety.report("Cannot update a nullable value using `with`.", targetSpan);
		targetId = typedValueId(BodyTyper.unwrapNullableId(b, targetId, session.relations));
		var type = compiler.types.Monomorphs.follow(b.exprTypeAt(targetId)),
			structure = anonymousFields(type);
		if (structure == null && !session.relations.isValueClass(type))
			fail(DiagnosticCode.TYPE_CONSTRAINT,
				'`with` updates a struct or an anonymous structure, not ${SemanticSignature.display(type)}',
				targetSpan);
		rejectUpdatedFields(body, id, type, structure);
		var held = session.numberedTemporary("__haxeon_with"),
			inner = new Scope(scope),
			binding = inner.define(held.name, type, span, true, null, false, null, held),
			mark = b.markStmts();
		if (structure == null)
			targetId = ValueCopy.bindId(session, b, targetId, type);
		b.pushStmt(b.emitVarId(binding.local, targetId, span));
		var resultId = structure == null
			? updatedStructId(body, id, held, binding, type, inner)
			: updatedStructureId(body, id, held, type, structure, inner);
		var count = b.stmtStack.length - mark,
			start = b.commitStmts(mark);
		scope.join([inner]);
		return b.emitBlockExpr(start, count, resultId, type, span);
	}

	/** Rejects a field written twice in the update `id` of a value of `type`, and one the type does not have. */
	function rejectUpdatedFields(body:AstBody, id:AstExprId, type:CompilerType,
			structure:Null<Array<AnonymousField>>):Void {
		var start = body.exprArg1At(id), seen:Map<String, Bool> = [];
		for (index in 0...body.exprAuxAt(id)) {
			var name = body.strings[body.poolAt(start + index * 3)],
				fieldSpan = body.extraSpanAt(body.poolAt(start + index * 3 + 2));
			if (seen.exists(name))
				fail(DiagnosticCode.DUPLICATE_PARAMETER_OR_FIELD, 'Duplicate field "$name" in `with`', fieldSpan);
			seen.set(name, true);
			var known = structure != null
				? anonymousField(structure, name) != null : ClassProperties.instanceField(session, type, name) != null;
			if (!known)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'${SemanticSignature.display(type)} has no field "$name" to update using `with`', fieldSpan);
			if (structure != null) {
				var updatedField = anonymousField(structure, name);
				if (updatedField != null && StructureProperties.hasAccessor(updatedField))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "This expression cannot be accessed for writing",
						fieldSpan);
			}
		}
		if (structure != null)
			for (field in structure)
				if (!seen.exists(field.name) && (!StructureProperties.canRead(field)
					|| StructureProperties.hasAccessor(field)))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						"This expression cannot be accessed for reading", body.exprSpanAt(id));
	}

	/** Stores the values of the struct update `id` in its copy `held`, which is its result. */
	function updatedStructId(body:AstBody, id:AstExprId, held:compiler.syntax.Ast.TemporaryLocal, binding:LocalBinding,
			type:CompilerType, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder, start = body.exprArg1At(id), span = body.exprSpanAt(id);
		for (index in 0...body.exprAuxAt(id)) {
			var name = body.strings[body.poolAt(start + index * 3)],
				valueSource:AstExprId = body.poolAt(start + index * 3 + 1),
				fieldSpan = body.extraSpanAt(body.poolAt(start + index * 3 + 2));
			if (FinalFieldRules.finalInstanceFieldOwner(session, type, name) == null) {
				bodyTyper.typeBuiltStatements([
					FieldAssignment(TemporaryVariable(held, span), name, body.decodeExpression(valueSource), fieldSpan)
				], scope, session.currentContext.expectedReturnType);
				continue;
			}
			// A `final` field of the copy is given its value here, as a constructor gives it: nothing has read the copy yet.
			PropertyWriteRules.rejectInstanceMutation(session, type, name, fieldSpan);
			var expected = bodyTyper.fieldType(type, name, fieldSpan),
				valueId = bodyTyper.coerceId(typeColumnarExpressionId(body, valueSource, scope, expected), expected,
					'field "$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(fieldSpan));
			valueId = session.nullSafety.guardLegacyToStrictFieldReceiverId(b, valueId, expected, type);
			valueId = session.representation.storedFieldId(b, type, name, valueId, fieldSpan);
			b.pushStmt(b.emitFieldAssignId(b.emitLocal(binding.local, type, fieldSpan), name, valueId, fieldSpan));
		}
		return b.emitLocal(binding.local, type, span);
	}

	/** The object literal the structure update `id` of `held` makes: the fields it keeps, then its values as written. */
	function updatedStructureId(body:AstBody, id:AstExprId, held:compiler.syntax.Ast.TemporaryLocal, type:CompilerType,
			structure:Array<AnonymousField>, scope:Scope):TypedExprId {
		var b = bodyTyper.activeBuilder,
			start = body.exprArg1At(id),
			count = body.exprAuxAt(id),
			span = body.exprSpanAt(id),
			names:Array<String> = [],
			updated:Map<String, Bool> = [for (index in 0...count) body.strings[body.poolAt(start + index * 3)] => true],
			mark = b.markExprs();
		for (field in structure)
			if (!updated.exists(field.name)) {
				var keptId = bodyTyper.typeExpressionId(Member(TemporaryVariable(held, span), field.name, span), scope);
				names.push(field.name);
				b.pushExpr(bodyTyper.coerceId(keptId, field.type, 'object field "${field.name}"'));
			}
		for (index in 0...count) {
			var name = body.strings[body.poolAt(start + index * 3)],
				field = anonymousField(structure, name);
			if (field == null)
				throw new InternalError('Updated field "$name" was not checked', span);
			var valueId = typeColumnarExpressionId(body, body.poolAt(start + index * 3 + 1), scope, field.type);
			names.push(name);
			b.pushExpr(bodyTyper.coerceId(valueId, field.type, 'object field "$name"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(b.exprSpanAt(valueId))));
		}
		anonymousTypeRegistry.register(type);
		return b.emitObjectLiteralIds(switch type {
			case TAnonymous(name, _): name;
			default: "";
		}, names, names.length == 0 ? 0 : b.commitExprs(mark), false, type, span);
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

	function typeNativeLayoutQueryId(kind:compiler.syntax.Ast.NativeLayoutQueryKind, type:AstType, field:Null<String>,
			span:SourceSpan, scope:Scope):TypedExprId {
		var resolved = session.declarations.resolve(type, span, session.currentContext.typeSubstitutions);
		if (kind == TypeInfo)
			return typeNativeTypeInfoId(resolved, span);
		// A type parameter's layout is its representation's: the elaboration pass makes the query (`layoutQuery`).
		if (deferredLayout(resolved))
			return bodyTyper.activeBuilder.emitParameterOperationIds(LayoutQuery(kind, resolved, field), 0, 0, TInt,
				span);
		return layoutQueryId(kind, resolved, field, span);
	}

	/** `sizeof`, `alignof`, `offsetof` or `typeInfo` (`kind`) of `resolved`, which is no type parameter. */
	public function layoutQueryId(kind:compiler.syntax.Ast.NativeLayoutQueryKind, resolved:CompilerType,
			field:Null<String>, span:SourceSpan):TypedExprId {
		if (kind == TypeInfo)
			return typeNativeTypeInfoId(resolved, span);
		var size:Int;
		var recordName:Null<String> = switch resolved {
			case TInstance(NominalKind.NativeValue, name, _): name.name;
			case TInstance(NominalKind.Class, name, _) if (isFlatStructById(name)): name.name;
			case _: null;
		};
		if (recordName != null)
			return typeRecordLayoutQueryId(recordName, kind, field, span);
		if (kind == OffsetOf)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "offsetof requires a flat struct or native value record type", span);
		var hxiType = try NativeLayout.fieldType(resolved) catch (_:haxe.Exception) {
			fail(DiagnosticCode.NATIVE_OR_CATCH, 'Type "$resolved" has no fixed native ABI layout', span);
			cast null;
		}, layout = HxiAbi.forTarget(session.nativeAbiTarget).layout(hxiType);
		if (layout == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
				'Type "$resolved" has no fixed native ABI layout for "${session.nativeAbiTarget}"', span));
		size = switch kind {
			case SizeOf: layout.size;
			case AlignOf: layout.align;
			case OffsetOf: 0;
			case TypeInfo: throw new InternalError("typeInfo was dispatched before scalar layout query handling");
		};
		return bodyTyper.activeBuilder.emitIntLiteral(size, TInt, span);
	}

	/**
	 * Whether a layout query (`sizeof<T>()`, `alignof<T>()`, `offsetof`, `typeInfo<T>()`) is of a type parameter, whose layout is
	 * each specialization's: a body is typed with its type parameters as themselves only to be checked (a generic function or an
	 * abstract's member nothing calls) or for its signature, and no code comes from it, so the query gives a placeholder there
	 * and is checked in each specialization.
	 */
	public static function deferredLayout(type:CompilerType):Bool
		return type.match(TTypeParameter(_, _));

	function isFlatStructById(id:DeclarationId):Bool {
		var declaration = session.classDecls.headerById(id.symbol);
		return declaration != null
			&& (declaration.isStruct == true || hasCRepresentation(declaration))
			&& StructProperties.satisfies(session.declarations, TInstance(NominalKind.Class, id, []),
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

	function typeRecordLayoutQueryId(name:String, kind:compiler.syntax.Ast.NativeLayoutQueryKind, field:Null<String>,
			span:SourceSpan):TypedExprId {
		var layout = session.nativeLayoutsByName.get(name);
		if (layout == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
				'Record "$name" has no layout for ABI target "${session.nativeAbiTarget}"', span));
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
		return bodyTyper.activeBuilder.emitIntLiteral(size, TInt, span);
	}

	/** The type of `typeInfo<T>()`'s value, which the module that makes it declares. */
	public function typeInfoType(span:SourceSpan):CompilerType {
		if (session.declarations.aliases.entry(StdlibNames.TYPE_INFO) == null)
			fail(DiagnosticCode.NATIVE_OR_CATCH, "typeInfo requires the standard library", span);
		return session.declarations.resolve(NamedType(StdlibNames.TYPE_INFO), span);
	}

	function typeNativeTypeInfoId(resolved:CompilerType, span:SourceSpan):TypedExprId {
		var type = typeInfoType(span);
		// A type parameter's descriptor is its representation's: the elaboration pass makes it (`layoutQuery`).
		if (deferredLayout(resolved))
			return bodyTyper.activeBuilder.emitParameterOperationIds(LayoutQuery(TypeInfo, resolved, null), 0, 0, type,
				span);
		// The helper makes the descriptor; describing the type here checks it where it is asked for, and types the caller again
		// with an edit that changes the descriptor.
		requireNativeTypeDescriptor(resolved, span);
		return bodyTyper.activeBuilder.emitCallIds(TypeInfoGenerator.request(session, resolved, span), 0, 0, type,
			span);
	}

	/** The descriptor `typeInfo` gives of `resolved`, an error at `span` when it has none. */
	public function requireNativeTypeDescriptor(resolved:CompilerType, span:SourceSpan):NativeTypeDescriptorData {
		var recordId = descriptorRecordId(resolved);
		if (recordId == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
				'typeInfo requires a struct or legacy C value record, got "${SemanticSignature.display(resolved)}"',
				span));
		return buildNativeTypeDescriptor(resolved)
			?? throw new CompileError(new Diagnostic(DiagnosticCode.NATIVE_OR_CATCH,
			'Value "${recordId.name}" has no source declaration for typeInfo', span));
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
	/** Shares the parent typer's prepared annotation values with a class-body worker (immutable after `prepareNativeTypeAnnotations`). */
	public function shareAnnotationValues(parent:ExpressionTyper):Void
		typedAnnotationValues = parent.typedAnnotationValues;

	public function prepareNativeTypeAnnotations(program:AstProgram,
			?semantic:compiler.semantic.SemanticProgram):Void {
		typedAnnotationValues = [];
		if (semantic != null && semantic.hasNativeAnnotations == false)
			return;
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
		for (declaration in program.abstracts) {
			var metadata = declaration.metadata;
			if (declaration.values != null && metadata != null && hasMetadata(metadata, "annotation")) {
				if (structSchemas.exists(declaration.name))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Duplicate annotation declaration "${declaration.name}"',
						declaration.span);
				validateAnnotationMarker(metadata);
				var underlying = session.declarations.resolve(declaration.underlying, declaration.span);
				if (!isAnnotationScalar(underlying))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation enum abstract "${declaration.name}" must use a supported scalar representation',
						declaration.span);
				abstractSchemas.set(declaration.name, declaration);
			}
		}

		var annotationNames:Map<String, Bool> = [];
		var anyAnnotation = false;
		for (name in structSchemas.keys()) {
			annotationNames.set(name, true);
			anyAnnotation = true;
		}
		for (name in abstractSchemas.keys()) {
			annotationNames.set(name, true);
			anyAnnotation = true;
		}
		if (!anyAnnotation) {
			for (declaration in program.classes)
				if (isStructDeclaration(session.classDecls.get(declaration.name))) {
					if (declaration.metadata.length > 0)
						typeAnnotationUses(declaration.metadata, declaration.name, annotationNames, structSchemas,
							abstractSchemas, null);
					for (field in declaration.fields)
						if (!field.isStatic && field.metadata.length > 0)
							typeAnnotationUses(field.metadata, declaration.name + "." + field.name, annotationNames,
								structSchemas, abstractSchemas, null);
				}
			if (semantic != null)
				semantic.hasNativeAnnotations = false;
			return;
		}
		if (semantic != null)
			semantic.hasNativeAnnotations = true;
		for (name in structSchemas.keys()) {
			var schema = structSchemas.get(name);
			if (schema == null)
				continue;
			if (schema.typeParameters.length > 1)
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
					'Annotation struct "$name" supports at most one type parameter', schema.span);
			var paramSubs:Null<Map<String, CompilerType>> = null;
			var typeParam:Null<String> = null;
			if (schema.typeParameters.length == 1) {
				typeParam = schema.typeParameters[0];
				paramSubs = [typeParam => TTypeParameter(DeclarationId.of(name), typeParam)];
			}
			for (field in schema.fields) {
				var fieldType = field.type;
				if (fieldType == null)
					throw new InternalError('Annotation field "$name.${field.name}" is missing a type');
				var expected = session.declarations.resolve(fieldType, field.span, paramSubs);
				if (!isAnnotationScalar(expected)
					&& !(typeParam != null && isAnnotationTypeParameter(expected, name, typeParam)))
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						'Annotation field "${name}.${field.name}" must use a supported scalar type',
						field.span);
				var fieldInit = field.initializer;
				if (fieldInit != null && (typeParam == null || !isAnnotationTypeParameter(expected, name, typeParam)))
					typeAnnotationArgument(field.name, expected, fieldInit, {
						name: name,
						arguments: [],
						span: field.span
					});
			}
		}

		for (declaration in program.classes)
			if (isStructDeclaration(session.classDecls.get(declaration.name))) {
				typeAnnotationUses(declaration.metadata, declaration.name, annotationNames, structSchemas,
					abstractSchemas, null);
				var declSubs:Null<Map<String, CompilerType>> = declaration.typeParameters.length == 0 ? null : [
					for (param in declaration.typeParameters)
						param => TTypeParameter(DeclarationId.of(declaration.name), param)
				];
				for (field in declaration.fields)
					if (!field.isStatic && field.metadata.length > 0) {
						var fieldType = field.type == null ? null : session.declarations.resolve(field.type,
							field.span, declSubs);
						typeAnnotationUses(field.metadata, declaration.name + "." + field.name, annotationNames,
							structSchemas, abstractSchemas, fieldType);
					}
			}
	}

	function typeAnnotationUses(metadata:Array<AstMetadata>, owner:String, annotationNames:Map<String, Bool>,
			structSchemas:Map<String, AstClass>,
			abstractSchemas:Map<String, AstAbstract>,
			targetFieldType:Null<CompilerType>):Void {
		var seen:Map<String, Bool> = [];
		for (annotation in metadata) {
			if (annotation.name == "annotation" || isBuiltInMetadata(annotation.name))
				continue;
			// A struct may declare an annotation with the name of one of these, which is then both.
			if (!annotationNames.exists(annotation.name)
				&& (annotation.name == "name" || WireCodecGenerator.isConstraint(annotation.name)))
				continue;
			if (!annotationNames.exists(annotation.name))
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Unknown annotation "${annotation.name}" on "$owner"',
					annotation.span);
			if (seen.exists(annotation.name))
				fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Annotation "${annotation.name}" is repeated on "$owner"',
					annotation.span);
			seen.set(annotation.name, true);
			var arguments:Array<NativeTypeAnnotationArgument> = [];
			var structSchema = structSchemas.get(annotation.name);
			if (structSchema != null) {
				var fields = [for (field in structSchema.fields) if (!field.isStatic) field],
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
				var typeSubs:Null<Map<String, CompilerType>> = null;
				if (structSchema.typeParameters.length == 1) {
					if (targetFieldType == null)
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Generic annotation "${annotation.name}" can only be applied to a typed field',
							annotation.span);
					var substituted = switch targetFieldType {
						case TNullable(inner) if (isAnnotationScalar(inner)): inner;
						default: targetFieldType;
					};
					if (!isAnnotationScalar(substituted))
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Generic annotation "${annotation.name}" requires a scalar field type on "$owner"',
							annotation.span);
					typeSubs = [structSchema.typeParameters[0] => substituted];
				}
				for (index in 0...fields.length) {
					var field = fields[index],
						fieldType = field.type;
					if (fieldType == null)
						throw new InternalError('Annotation field "${annotation.name}.${field.name}" is missing a type');
					var expected = session.declarations.resolve(fieldType, field.span, typeSubs),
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
					} else
						arguments.push(typeAnnotationArgument(field.name, expected, expression, annotation));
				}
			} else {
				var schema = abstractSchemas.get(annotation.name);
				if (schema == null)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, 'Unknown annotation "${annotation.name}" on "$owner"',
						annotation.span);
				else {
					var expected = session.declarations.resolve(schema.underlying, schema.span);
					if (annotation.arguments.length != 1)
						fail(DiagnosticCode.ANNOTATION_OR_SCHEMA,
							'Annotation "${annotation.name}" expects one argument, got ${annotation.arguments.length}',
							annotation.span);
					var nominal = TAbstract(DeclarationId.of(schema.name), [], expected),
						b = bodyTyper.pushBuilder(),
						value:NativeTypeAnnotationValue;
					try {
						var typedId = bodyTyper.coerceId(bodyTyper.typeExpressionId(annotation.arguments[0],
							new Scope(), nominal), nominal, 'annotation argument "value"',
							DiagnosticCode.ANNOTATION_OR_SCHEMA);
						value = annotationConstantId(b, typedId, annotation);
						bodyTyper.abortBuilder();
					} catch (error:haxe.Exception) {
						bodyTyper.abortBuilder();
						throw error;
					}
					arguments.push({
						name: "value",
						type: SemanticSignature.type(expected),
						value: value
					});
				}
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
			case NamedArgument(assignedName, value, span): {
				name: assignedName,
				value: value,
				span: span
			};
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
		var b = bodyTyper.pushBuilder(),
			value:NativeTypeAnnotationValue;
		try {
			var typedId = bodyTyper.coerceId(bodyTyper.typeExpressionId(expression, new Scope(), expected), expected,
				'annotation argument "$name"', DiagnosticCode.ANNOTATION_OR_SCHEMA);
			value = annotationConstantId(b, typedId, annotation);
			bodyTyper.abortBuilder();
		} catch (error:haxe.Exception) {
			bodyTyper.abortBuilder();
			throw error;
		}
		return {name: name, type: SemanticSignature.type(expected), value: value};
	}

	function annotationConstantId(b:TypedBodyBuilder, id:TypedExprId,
			annotation:AstMetadata):NativeTypeAnnotationValue
		return switch b.exprKindAt(id) {
			case KIntLiteral: IntValue(b.exprArg0At(id));
			case KFloatLiteral if (Math.isFinite(b.floatAt(b.exprArg0At(id)))): FloatValue(b.floatAt(b.exprArg0At(id)));
			case KStringLiteral: StringValue(b.stringAt(b.exprArg0At(id)));
			case KBoolLiteral: BoolValue(b.exprArg0At(id) != 0);
			case KNullLiteral: NullValue;
			case KNullableWrap | KAbiCast | KParameterConversion:
				annotationConstantId(b, b.exprArg0At(id), annotation);
			case KNegate:
				var innerId = b.exprArg0At(id);
				switch b.exprKindAt(innerId) {
					case KIntLiteral: IntValue(-b.exprArg0At(innerId));
					case KFloatLiteral if (Math.isFinite(b.floatAt(b.exprArg0At(innerId)))):
						FloatValue(-b.floatAt(b.exprArg0At(innerId)));
					case _: invalidAnnotationConstant(annotation);
				}
			case KIntToFloat:
				var innerId = b.exprArg0At(id);
				switch b.exprKindAt(innerId) {
					case KIntLiteral: FloatValue(b.exprArg0At(innerId));
					case KNegate:
						var negatedId = b.exprArg0At(innerId);
						switch b.exprKindAt(negatedId) {
							case KIntLiteral: FloatValue(-b.exprArg0At(negatedId));
							case _: invalidAnnotationConstant(annotation);
						}
					case _: invalidAnnotationConstant(annotation);
				}
			case KFloatToInt:
				var innerId = b.exprArg0At(id);
				switch b.exprKindAt(innerId) {
					case KFloatLiteral: IntValue(Std.int(b.floatAt(b.exprArg0At(innerId))));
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
			if (annotation.name == "rename") {
				if (annotation.arguments.length != 1)
					fail(DiagnosticCode.ANNOTATION_OR_SCHEMA, "@:rename requires exactly one string literal",
						annotation.span);
				var renamed = switch annotation.arguments[0] {
					case StringLiteral(value, _): value;
					case _: throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
						"@:rename requires exactly one string literal", annotation.span));
				};
				result.push({
					name: "rename",
					arguments: [{name: "value", type: "String", value: StringValue(renamed)}]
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
			} else if (annotation.name == "name" && annotation.arguments.length == 1) {
				switch annotation.arguments[0] {
					case StringLiteral(value, _):
						result.push({
							name: "name",
							arguments: [{name: "value", type: "String", value: StringValue(value)}]
						});
					case _:
				}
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

	static function isAnnotationTypeParameter(type:CompilerType, owner:String, param:String):Bool
		return switch type {
			case TTypeParameter(o, p) if (o.name == owner && p == param): true;
			case TNullable(inner): isAnnotationTypeParameter(inner, owner, param);
			default: false;
		};

	static function isBuiltInMetadata(name:String):Bool
		return switch name {
			case "access" | "allow" | "annotation" | "arrayAccess" | "assertLayout" | "borrowed" | "cNative"
				| "escaping" | "expose"
				| "flat"
				| "forward" | "from" | "hiddenUnless" | "hlNative" | "hlType" | "id" | "isVar" | "keep" | "nonBlocking"
				| "metadata"
				| "noCompletion" | "noInline" | "nullSafety" | "omitNull" | "op" | "optional" | "portable"
				| "privateAccess"
				| "pure"
				| "rename" | "renamedFrom" | "repr" | "value" | "wire": true;
			case _: false;
		};

	function buildNativeTypeDescriptor(resolved:CompilerType):Null<NativeTypeDescriptorData> {
		var id = descriptorRecordId(resolved);
		if (id == null)
			return null;
		var name = id.name, declaration = session.classDecls.getById(id.symbol);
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

	function comments():DeclarationComments {
		var cached = declarationComments;
		if (cached == null)
			declarationComments = cached = new DeclarationComments(session.env.written);
		return cached;
	}

	function descriptorDoc(comment:Documentation, span:SourceSpan):Null<String> {
		var reads = session.declarations.reads;
		if (reads != null && span.file.origin.byteLength > 0)
			reads.read(compiler.semantic.DeclarationFacts.FactAspect.Snapshot, span.file.path);
		var prose = DeclarationComments.prose(comment);
		return prose.length == 0 ? null : prose;
	}

	function descriptorEnumValues(type:CompilerType):Null<Array<String>> {
		switch type {
			case TAbstract(_, _, _):
				if (!TypeRelations.abstractRepresentation(type).match(TString))
					return null;
				var closed = bodyTyper.closedEnumAbstractValues(type);
				if (closed == null || closed.length == 0)
					return null;
				var values:Array<String> = [];
				for (entry in closed) {
					if (!StringTools.startsWith(entry.key, "string:"))
						return null;
					var raw = entry.key.substr("string:".length);
					if (values.indexOf(raw) < 0)
						values.push(raw);
				}
				return values.length == 0 ? null : values;
			default:
				return null;
		}
	}

	function descriptorNode(fieldName:String, type:CompilerType, offset:Null<Int>, annotations:Array<String>,
			annotationValues:Array<NativeTypeAnnotationData>, visiting:Array<String>,
			defaultValue:Null<NativeTypeDescriptorDefault> = null,
			doc:Null<String> = null):NativeTypeDescriptorField {
		var id = descriptorRecordId(type),
			name = id == null ? null : id.name,
			recursive = name != null && visiting.indexOf(name) >= 0,
			facts = StructProperties.evaluate(session.declarations, type),
			layout = facts.flat ? descriptorLayout(type) : null,
			// A generic struct is no native layout: described by its type and arguments, not its fields.
			declaration = id == null ? null : session.classDecls.getById(id.symbol),
			generic = declaration != null && declaration.typeParameters.length > 0,
			nested = recursive || name == null || declaration == null || generic ? [] : descriptorFields(name,
				declaration, visiting),
			arguments = descriptorArguments(type, visiting),
			directId = directDescriptorRecordId(type),
			directDeclaration = directId == null ? null : session.classDecls.getById(directId.symbol),
			recordAnnotations = directDeclaration == null ? null : [
				for (metadata in directDeclaration.metadata)
					metadata.name
			],
			recordAnnotationValues = directDeclaration == null ? null : typedMetadata(directDeclaration.metadata),
			recordDoc = directDeclaration == null ? null : descriptorDoc(comments().ofType(directDeclaration.name,
				directDeclaration.span, directDeclaration.metadata), directDeclaration.span);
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
			recursive: recursive,
			quantity: AbstractUnits.quantityDescriptor(session, bodyTyper, type),
			enumValues: descriptorEnumValues(type),
			doc: doc,
			record: generic || declaration == null ? null : name,
			recordAnnotations: recordAnnotations,
			recordAnnotationValues: recordAnnotationValues,
			recordDoc: recordDoc
		};
	}

	function descriptorFields(name:String, declaration:AstClass,
			visiting:Array<String>):Array<NativeTypeDescriptorField> {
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
					defaultValue = descriptorDefaultValue(name, field.name, fieldType, field.initializer, field.span),
					fieldDoc = descriptorDoc(comments().ofMember(name, field.name, field.span, field.metadata),
						field.span);
				fields.push(descriptorNode(field.name, fieldType, offsets.get(field.name), fieldAnnotations,
					typedMetadata(field.metadata), nestedVisiting, defaultValue, fieldDoc));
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
		// A computed default runs in the struct's memberwise initializer, so the descriptor holds none; a literal it cannot hold is
		// an error.
		if (value == null && !isLiteralDefault(initializer))
			return null;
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
			throw new CompileError(new Diagnostic(DiagnosticCode.ANNOTATION_OR_SCHEMA,
				'Native descriptor field "$owner.$fieldName" has an unsupported default: $reason', span));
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
			case TAbstract(_, _, representation):
				switch initializer {
					case QuantityLiteral(spelling, suffix, span):
						var resolved = AbstractUnits.resolveQuantityLiteral(session, bodyTyper, spelling, suffix,
							type, span);
						sameType(resolved.type, type) ? FloatValue(resolved.value) : null;
					case Negate(QuantityLiteral(spelling, suffix, span), _):
						var resolved = AbstractUnits.resolveQuantityLiteral(session, bodyTyper, spelling, suffix,
							type, span);
						sameType(resolved.type, type) ? FloatValue(-resolved.value) : null;
					case _: descriptorDefaultConstant(representation, initializer);
				};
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
				(integer == null || !NativeTypeDescriptor.integerDefaultFits('native-scalar:$name',
					integer)) ? null : IntValue(integer);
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

	static function isLiteralDefault(initializer:AstExpression):Bool
		return switch initializer {
			case NullLiteral(_) | BoolLiteral(_, _) | StringLiteral(_, _) | QuantityLiteral(_, _, _)
				| Negate(QuantityLiteral(_, _, _), _): true;
			case _: floatDefaultLiteral(initializer) != null;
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
		return [for (argument in arguments) {
			var argId = directDescriptorRecordId(argument.type),
				argDecl = argId == null ? null : session.classDecls.getById(argId.symbol),
				argAnnotations = argDecl == null ? [] : [for (metadata in argDecl.metadata) metadata.name],
				argAnnotationValues = argDecl == null ? [] : typedMetadata(argDecl.metadata),
				argDoc = argDecl == null ? null : descriptorDoc(comments().ofType(argDecl.name, argDecl.span,
					argDecl.metadata), argDecl.span);
			descriptorNode(argument.name, argument.type, null, argAnnotations, argAnnotationValues, visiting,
				null, argDoc);
		}];
	}

	function directDescriptorRecordId(type:CompilerType):Null<DeclarationId>
		return switch type {
			case TInstance(NominalKind.NativeValue, name, _): name;
			case TInstance(NominalKind.Class, name,
				_) if (isStructDeclaration(session.classDecls.headerById(name.symbol))): name;
			case _: null;
		};

	function descriptorLayout(type:CompilerType):Null<{size:Int, alignment:Int}> {
		var recordId = descriptorRecordId(type);
		if (recordId != null) {
			var record = session.nativeLayoutsByName.get(recordId.name);
			return record == null ? null : {size: record.size, alignment: record.alignment};
		}
		var nativeType:compiler.ffi.hxi.HxiModel.HxiType;
		try {
			nativeType = NativeLayout.fieldType(type);
		} catch (_:haxe.Exception) {
			return null;
		}
		var layout = HxiAbi.forTarget(session.nativeAbiTarget).layout(nativeType);
		return layout == null ? null : {size: layout.size, alignment: layout.align};
	}

	function descriptorRecordId(type:CompilerType):Null<DeclarationId>
		return switch type {
			case TInstance(NominalKind.NativeValue, name, _): name;
			case TInstance(NominalKind.Class, name,
				_) if (isStructDeclaration(session.classDecls.headerById(name.symbol))): name;
			case TNullable(element): descriptorRecordId(element);
			case TAbstract(_, _, representation): descriptorRecordId(representation);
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

	/** `0...held.length`, the indices of the array or span a loop holds. */
	public static function indexRange(held:TemporaryLocal, span:SourceSpan):AstExpression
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
				span, elementSpan, true)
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
	function keyValueComprehensionId(keyName:String, keySpan:SourceSpan, valueName:String, valueSpan:SourceSpan,
			iterable:AstExpression, typedIterableId:TypedExprId, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>,
			make:(AstExpression, String, Array<AstStatement>) -> AstExpression):TypedExprId {
		var b = bodyTyper.activeBuilder,
			type = b.exprTypeAt(typedIterableId);
		if (!IterationProtocol.structuralIterator(type) && !type.match(TIterator(_)))
			return TypedExprId.NONE;
		var held = session.numberedTemporary("__haxeon_key_value_iterator"),
			entry = session.temporaryName("__haxeon_key_value_entry"),
			bindings:Array<AstStatement> = [
				VarDeclaration(keyName, null, Member(DeclaredVariable(entry, span.start, span), "key", span), span,
					keySpan, true),
				VarDeclaration(valueName, null, Member(DeclaredVariable(entry, span.start, span), "value", span), span,
					valueSpan, true)
			];
		return bodyTyper.typeExpressionId(BlockExpression([
			TemporaryDeclaration(held, null,
				StatementTyper.keyValueSourceOf(session, iterable, type, b.exprSpanAt(typedIterableId), span), span)
		], make(TemporaryVariable(held, span), entry, bindings), span), scope, expectedType);
	}

	/**
	 * A comprehension's iterable, a range literal as the range itself: a comprehension walks a range by its bounds and knows its
	 * length up front, where a range used as a value is an `Iterator<Int>`.
	 */
	static function iteratedRangeId(b:TypedBodyBuilder, iterableId:TypedExprId):TypedExprId
		return b.exprKindAt(iterableId) == KRange && !b.exprTypeAt(iterableId).match(TRange)
			? b.cloneExprWithType(iterableId, TRange) : iterableId;

	public function typeArrayComprehensionId(keyName:String, valueName:Null<String>, iterable:AstExpression,
			predicate:Null<AstExpression>, value:AstExpression, flattened:Bool, span:SourceSpan, keySpan:SourceSpan,
			valueSpan:Null<SourceSpan>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder,
			declaredIterableId = iteratedRangeId(b, bodyTyper.typeExpressionId(iterable, scope)),
			typedIterableId = BodyTyper.unwrapNullableId(b, TypeParameterMembers.iterableViewId(session, bodyTyper, b,
				declaredIterableId, valueName != null), session.relations);
		session.nullSafety.checkIterableId(b, declaredIterableId);
		if (valueName == null && IterationProtocol.indexed(b.exprTypeAt(typedIterableId))) {
			var held = session.numberedTemporary("__haxeon_span"),
				index = session.temporaryName("__haxeon_index");
			return bodyTyper.typeExpressionId(BlockExpression([TemporaryDeclaration(held, null, iterable, span)],
				ArrayComprehension(index, null, indexRange(held, span),
				bindOptional(keyName, keySpan, held, index, span, predicate, span),
				bindElement(keyName, keySpan, held, index, span, value, span), flattened, span, span, null), span),
				scope, expectedType);
		}
		var declared = IterationProtocol.declaredBy(session.declarations, b.exprTypeAt(typedIterableId),
			valueName != null);
		if (declared != null) {
			var call = MethodCall(iterable, declared, [], span);
			return typeArrayComprehensionId(keyName, valueName, call, predicate, value, flattened, span, keySpan,
				valueSpan, scope, expectedType);
		}
		if (IterationProtocol.structuralIterator(b.exprTypeAt(typedIterableId)))
			IterationProtocol.invalidateEffects(session, scope);
		var forwardedArray = AbstractForwarding.arrayStorage(session, b.exprTypeAt(typedIterableId), "iterator");
		if (forwardedArray != null)
			typedIterableId = session.representation.boundaryCastId(b, typedIterableId, forwardedArray);
		var forwardedMap = AbstractForwarding.mapStorage(session, b.exprTypeAt(typedIterableId),
			valueName == null ? "iterator" : "keyValueIterator");
		if (forwardedMap != null)
			typedIterableId = session.representation.boundaryCastId(b, typedIterableId, forwardedMap);
		if (valueName == null
			&& IterationProtocol.structuralIterator(b.exprTypeAt(typedIterableId))
			&& IterationProtocol.method(session.declarations, b.exprTypeAt(typedIterableId), "iterator") != null)
			typedIterableId = BodyTyper.unwrapNullableId(b,
				IterationProtocol.callId(session, b, typedIterableId, "iterator"), session.relations);
		typedIterableId = BuiltinMethodCalls.iterationParameterSourceId(b, typedIterableId, scope);
		var originalIterableId = typedIterableId,
			walk = BuiltinMethodCalls.mapLoopSourceId(b, typedIterableId, valueName),
			loopScope = new Scope(scope),
			keyType:Null<CompilerType> = null,
			bodyExpressions = predicate == null ? [value] : [predicate, value];
		LoopFlow.enterExpressions(session, scope, bodyExpressions, span, valueName == null ? [keyName] : [
			keyName,
			valueName
		]);
		if (valueName != null) {
			var entriesId = keyValueComprehensionId(keyName, keySpan, valueName,
				BindingWalker.valuePosition(valueSpan, span), iterable, typedIterableId, span, scope, expectedType,
				(entries, entry, bindings) -> {
					var filter = predicate;
					return ArrayComprehension(entry, null, entries,
						filter == null ? null : bindAround(bindings, filter, span),
						bindAround(bindings, value, span), flattened, span, span, null);
				});
			if (entriesId != TypedExprId.NONE)
				return entriesId;
		}
		if (walk != null) switch b.exprTypeAt(walk.mapId) {
			case TMap(key, mapValue):
				DeclaredConformance.requireMapRuntime(session, key, mapValue, span);
				keyType = walk.bindsKey ? key : mapValue;
			default: throw new InternalError("A map comprehension walks a map");
		} else switch b.exprTypeAt(typedIterableId) {
			case TArray(element):
				if (valueName != null) {
					var held = session.numberedTemporary("__haxeon_array");
					return bodyTyper.typeExpressionId(BlockExpression([TemporaryDeclaration(held, null, iterable,
						span)],
						ArrayComprehension(keyName, null, indexRange(held, span),
						bindOptional(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						predicate, span),
						bindElement(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						value, span),
						flattened, span, keySpan, null),
						span), scope, expectedType);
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
				keyType = valueName == null ? IterationProtocol.element(session.declarations,
					b.exprTypeAt(typedIterableId), false) : null;
				if (keyType == null)
					fail(DiagnosticCode.INDEX_OR_ITERATION,
						"Array comprehension requires an iterable or an iterator with hasNext():Bool and next()", span);
		}
		if (keyType == null)
			throw new InternalError("Array comprehension item type was not resolved");
		var keyBinding = loopScope.define(keyName, keyType, keySpan), valueBinding:Null<LocalBinding> = null;
		if (valueName != null)
			switch b.exprTypeAt(originalIterableId) {
				case TMap(_, mapValue):
					valueBinding = loopScope.define(valueName, mapValue, BindingWalker.valuePosition(valueSpan, span));
				default:
			}
		var mapId = valueName == null ? BuiltinMethodCalls.mapKeyIteratorSourceId(b, originalIterableId)
			: TypedExprId.NONE;
		if (mapId == TypedExprId.NONE && valueName == null)
			mapId = FlowAnalysis.mapKeySourceId(b, originalIterableId, scope);
		if (valueName == null
			&& !AstScan.mayRemoveMapEntries([for (expression in bodyExpressions) Expression(expression, span)],
			keyName)) {
			if (mapId != TypedExprId.NONE) {
				var keyId = b.emitLocal(keyBinding.local, keyType, span),
					entry = FlowAnalysis.mapEntryPlaceId(b, mapId, keyId, scope, true);
				if (entry != null)
					switch b.exprTypeAt(mapId) {
						case TMap(_, value):
							loopScope.refineExpression(entry, value,
								FlowAnalysis.entryFactsSurviveCallsId(scope, b, mapId, keyId));
						default:
					}
			}
		}
		session.currentContext.loopDepth++;
		var typedConditionId = predicate == null
			? TypedExprId.NONE : ConversionResolver.boolValueId(bodyTyper.typeExpressionId(predicate, loopScope, TBool),
			bodyTyper, Condition("if"));
		if (typedConditionId != TypedExprId.NONE && !b.exprTypeAt(typedConditionId).match(TBool))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "Array comprehension condition must be Bool", span);
		var valueScope = typedConditionId == TypedExprId.NONE ? loopScope : FlowAnalysis.narrowedScopeId(loopScope, b,
			typedConditionId, true, session);
		var expectedElement = arrayElementExpectation(expectedType),
			valueExpectation = (expectedElement != null && (switch value {
				case ArrayComprehension(_, _, _, _, _, true, _, _, _): true;
				case _: false;
			})) ? CompilerTypes.array(expectedElement) : expectedElement,
				typedValueId = bodyTyper.typeExpressionId(value, valueScope, valueExpectation),
				typedValueType = b.exprTypeAt(typedValueId),
				isFlattenedComp = b.exprKindAt(typedValueId) == KArrayComprehension
				&& b.poolAt(b.exprAuxAt(typedValueId) + 3) != 0,
				flattenedElement:Null<CompilerType> = isFlattenedComp ? bodyTyper.arrayElementType(typedValueType,
				span) : switch value {
			case ArrayComprehension(_, _, _, _, _, true, _, _, _): bodyTyper.arrayElementType(typedValueType, span);
			case _: null;
		},
			elementType = expectedElement == null
			? (flattenedElement == null ? typedValueType : flattenedElement) : expectedElement;
		session.currentContext.loopDepth--;
		if (expectedElement == null && flattenedElement == null && typedValueType.match(TNull)) {
			var variable = session.monomorphs.create("the element type of this array of nulls", span);
			if (variable != null)
				elementType = TNullable(variable);
		}
		if (flattenedElement == null)
			typedValueId = bodyTyper.coerceId(typedValueId, elementType, "array comprehension value",
				DiagnosticCode.TYPE_CONSTRAINT, ArrayItem);
		if (IterationProtocol.structuralIterator(b.exprTypeAt(typedIterableId))) {
			var resultType = CompilerTypes.array(elementType),
				resultName = new TypedLocal(session.temporaryName("$comprehension-result:")),
				resultId = b.emitLocal(resultName, resultType, span),
				appendStmt:TypedStmtId;
			if (flattenedElement != null) {
				var inner = new TypedLocal(session.temporaryName("$comprehension-item:")),
					innerMark = b.markStmts(),
					itemArgStart = b.commitExprIds([b.emitLocal(inner, elementType, span)]);
				b.pushStmt(b.emitExpressionStmtId(b.emitCollectionCallIds(resultId, "push", itemArgStart, 1, TInt,
					span), span));
				var innerStart = b.commitStmts(innerMark);
				appendStmt = b.emitForInId(inner, null, typedValueId, innerStart, 1, span);
			} else {
				var pushArgStart = b.commitExprIds([typedValueId]);
				appendStmt = b.emitExpressionStmtId(b.emitCollectionCallIds(resultId, "push", pushArgStart, 1, TInt,
					span), span);
			}
			return structuralComprehensionId(typedIterableId, keyBinding.local, typedConditionId, appendStmt,
				resultName, b.emitArrayLiteralIds(0, 0, resultType, span), resultId, span);
		}
		var valueLocal = valueName == null ? null : definedLocal(valueBinding, valueName);
		var compId = walk == null
			? b.emitArrayComprehensionId(keyBinding.local, null, typedIterableId, typedConditionId, typedValueId,
			flattened, CompilerTypes.array(elementType), span)
			: b.emitArrayComprehensionId(walk.bindsKey ? keyBinding.local : null,
			walk.bindsKey ? valueLocal : keyBinding.local, walk.mapId, typedConditionId, typedValueId, flattened,
			CompilerTypes.array(elementType), span);
		if (mapId != TypedExprId.NONE)
			b.attachExprExtra(compId, mapId);
		return compId;
	}

	public function typeMapComprehensionId(keyName:String, valueName:Null<String>, iterable:AstExpression,
			predicate:Null<AstExpression>, key:AstExpression, value:AstExpression, span:SourceSpan, keySpan:SourceSpan,
			valueSpan:Null<SourceSpan>, scope:Scope, expectedType:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder,
			declaredIterableId = iteratedRangeId(b, bodyTyper.typeExpressionId(iterable, scope)),
			typedIterableId = BodyTyper.unwrapNullableId(b, TypeParameterMembers.iterableViewId(session, bodyTyper, b,
				declaredIterableId, valueName != null), session.relations);
		session.nullSafety.checkIterableId(b, declaredIterableId);
		if (valueName == null && IterationProtocol.indexed(b.exprTypeAt(typedIterableId))) {
			var held = session.numberedTemporary("__haxeon_span"),
				index = session.temporaryName("__haxeon_index");
			return bodyTyper.typeExpressionId(BlockExpression([TemporaryDeclaration(held, null, iterable, span)],
				MapComprehension(index, null, indexRange(held, span),
				bindOptional(keyName, keySpan, held, index, span, predicate, span),
				bindElement(keyName, keySpan, held, index, span, key, span),
				bindElement(keyName, keySpan, held, index, span, value, span), span, span, null), span),
				scope, expectedType);
		}
		var declared = IterationProtocol.declaredBy(session.declarations, b.exprTypeAt(typedIterableId),
			valueName != null);
		if (declared != null) {
			var call = MethodCall(iterable, declared, [], span);
			return typeMapComprehensionId(keyName, valueName, call, predicate, key, value, span, keySpan, valueSpan,
				scope, expectedType);
		}
		if (IterationProtocol.structuralIterator(b.exprTypeAt(typedIterableId)))
			IterationProtocol.invalidateEffects(session, scope);
		var forwardedArray = AbstractForwarding.arrayStorage(session, b.exprTypeAt(typedIterableId), "iterator");
		if (forwardedArray != null)
			typedIterableId = session.representation.boundaryCastId(b, typedIterableId, forwardedArray);
		var forwardedMap = AbstractForwarding.mapStorage(session, b.exprTypeAt(typedIterableId),
			valueName == null ? "iterator" : "keyValueIterator");
		if (forwardedMap != null)
			typedIterableId = session.representation.boundaryCastId(b, typedIterableId, forwardedMap);
		if (valueName == null
			&& IterationProtocol.structuralIterator(b.exprTypeAt(typedIterableId))
			&& IterationProtocol.method(session.declarations, b.exprTypeAt(typedIterableId), "iterator") != null)
			typedIterableId = BodyTyper.unwrapNullableId(b,
				IterationProtocol.callId(session, b, typedIterableId, "iterator"), session.relations);
		typedIterableId = BuiltinMethodCalls.iterationParameterSourceId(b, typedIterableId, scope);
		var originalIterableId = typedIterableId,
			walk = BuiltinMethodCalls.mapLoopSourceId(b, typedIterableId, valueName),
			loopScope = new Scope(scope),
			itemType:Null<CompilerType> = null;
		LoopFlow.enterExpressions(session, scope, predicate == null ? [key, value] : [predicate, key, value], span,
			valueName == null ? [keyName] : [
				keyName,
				valueName
			]);
		if (valueName != null) {
			var entriesId = keyValueComprehensionId(keyName, keySpan, valueName,
				BindingWalker.valuePosition(valueSpan, span), iterable, typedIterableId, span, scope, expectedType,
				(entries, entry, bindings) -> {
					var filter = predicate;
					return MapComprehension(entry, null, entries,
						filter == null ? null : bindAround(bindings, filter, span),
						bindAround(bindings, key, span), bindAround(bindings, value, span), span, span, null);
				});
			if (entriesId != TypedExprId.NONE)
				return entriesId;
		}
		if (walk != null) switch b.exprTypeAt(walk.mapId) {
			case TMap(mapKey, mapValue):
				DeclaredConformance.requireMapRuntime(session, mapKey, mapValue, span);
				itemType = walk.bindsKey ? mapKey : mapValue;
			default: throw new InternalError("A map comprehension walks a map");
		} else switch b.exprTypeAt(typedIterableId) {
			case TArray(element):
				if (valueName != null) {
					var held = session.numberedTemporary("__haxeon_array");
					return bodyTyper.typeExpressionId(BlockExpression([TemporaryDeclaration(held, null, iterable,
						span)],
						MapComprehension(keyName, null, indexRange(held, span),
						bindOptional(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						predicate, span),
						bindElement(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						key, span),
						bindElement(valueName, BindingWalker.valuePosition(valueSpan, span), held, keyName, keySpan,
						value, span), span, keySpan, null),
						span), scope, expectedType);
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
				itemType = valueName == null ? IterationProtocol.element(session.declarations,
					b.exprTypeAt(typedIterableId), false) : null;
				if (itemType == null)
					fail(DiagnosticCode.INDEX_OR_ITERATION,
						"Map comprehension requires an iterable or an iterator with hasNext():Bool and next()", span);
		}
		if (itemType == null)
			throw new InternalError("Map comprehension item type was not resolved");
		var keyBinding = loopScope.define(keyName, itemType, keySpan), valueBinding:Null<LocalBinding> = null;
		if (valueName != null)
			switch b.exprTypeAt(originalIterableId) {
				case TMap(_, mapValue):
					valueBinding = loopScope.define(valueName, mapValue, BindingWalker.valuePosition(valueSpan, span));
				default:
			}
		session.currentContext.loopDepth++;
		var typedConditionId = predicate == null
			? TypedExprId.NONE : ConversionResolver.boolValueId(bodyTyper.typeExpressionId(predicate, loopScope, TBool),
			bodyTyper, Condition("if"));
		if (typedConditionId != TypedExprId.NONE && !b.exprTypeAt(typedConditionId).match(TBool))
			fail(DiagnosticCode.BOOLEAN_CONDITION, "Map comprehension condition must be Bool", span);
		var entryScope = typedConditionId == TypedExprId.NONE ? loopScope : FlowAnalysis.narrowedScopeId(loopScope, b,
			typedConditionId, true, session);
		var expected = mapExpectation(expectedType),
			typedKeyId = bodyTyper.typeExpressionId(key, entryScope, expected == null ? null : expected.key),
			typedValueId = bodyTyper.typeExpressionId(value, entryScope, expected == null ? null : expected.value),
			resultKey = expected == null ? b.exprTypeAt(typedKeyId) : expected.key,
			resultValue = expected == null ? b.exprTypeAt(typedValueId) : expected.value;
		session.currentContext.loopDepth--;
		typedKeyId = bodyTyper.coerceId(typedKeyId, resultKey, "map comprehension key", DiagnosticCode.TYPE_CONSTRAINT,
			ParameterOf("set", "k"));
		typedValueId = bodyTyper.coerceId(typedValueId, resultValue, "map comprehension value",
			DiagnosticCode.TYPE_CONSTRAINT, ParameterOf("set", "v"));
		DeclaredConformance.requireMapRuntime(session, resultKey, resultValue, span);
		if (IterationProtocol.structuralIterator(b.exprTypeAt(typedIterableId))) {
			var resultType = CompilerTypes.map(resultKey, resultValue),
				resultName = new TypedLocal(session.temporaryName("$comprehension-result:")),
				resultId = b.emitLocal(resultName, resultType, span);
			return structuralComprehensionId(typedIterableId, keyBinding.local, typedConditionId,
				b.emitMapAssignId(resultId, typedKeyId, typedValueId, span), resultName,
				b.emitMapLiteralIds(0, 0, resultType, span), resultId, span);
		}
		var valueLocal = valueName == null ? null : definedLocal(valueBinding, valueName);
		return walk == null
			? b.emitMapComprehensionId(keyBinding.local, null, typedIterableId, typedConditionId, typedKeyId,
			typedValueId, CompilerTypes.map(resultKey, resultValue), span)
			: b.emitMapComprehensionId(walk.bindsKey ? keyBinding.local : null,
			walk.bindsKey ? valueLocal : keyBinding.local, walk.mapId, typedConditionId, typedKeyId, typedValueId,
			CompilerTypes.map(resultKey, resultValue), span);
	}

	function structuralComprehensionId(iterableId:TypedExprId, item:TypedLocal, conditionId:TypedExprId,
			appendStmt:TypedStmtId, resultName:TypedLocal, initialId:TypedExprId, resultId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder,
			held = new TypedLocal(session.temporaryName("$comprehension-iterator:")),
			receiverId = b.emitLocal(held, b.exprTypeAt(iterableId), span),
			bodyMark = b.markStmts();
		b.pushStmt(b.emitVarId(item, IterationProtocol.callId(session, b, receiverId, "next"), span));
		if (conditionId == TypedExprId.NONE)
			b.pushStmt(appendStmt);
		else
			b.pushStmt(b.emitIfSingle(conditionId, appendStmt, span));
		var bodyCount = b.stmtStack.length - bodyMark,
			bodyStart = b.commitStmts(bodyMark),
			blockMark = b.markStmts();
		b.pushStmt(b.emitVarId(resultName, initialId, span));
		b.pushStmt(b.emitVarId(held, iterableId, span));
		b.pushStmt(b.emitWhileId(IterationProtocol.callId(session, b, receiverId, "hasNext"), bodyStart, bodyCount,
			span));
		return b.emitBlockSince(blockMark, resultId, b.exprTypeAt(resultId), span);
	}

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
			catch (error:haxe.Exception) {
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
			defaultScope = new Scope(scope),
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
			var caseScope = new Scope(scope),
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
				caseScopes.push(new Scope(scope));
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

	function dynamicOperation1Id(name:String, operandId:TypedExprId, result:CompilerType,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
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

	function dynamicOperation2Id(name:String, leftId:TypedExprId, rightId:TypedExprId, result:CompilerType,
			span:SourceSpan, orderable:Bool = false):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftDyn = sameType(lt, TDynamic), rightDyn = sameType(rt, TDynamic);
		if (!leftDyn && !rightDyn)
			return TypedExprId.NONE;
		if (!leftDyn && !isNumeric(lt) && !(orderable && sameType(lt, TString)))
			return TypedExprId.NONE;
		if (!rightDyn && !isNumeric(rt) && !(orderable && sameType(rt, TString)))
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

	function negateTypedId(vId:TypedExprId, span:SourceSpan, scope:Scope):TypedExprId {
		var overloaded = callResolver.abstracts.typeAbstractOperator1Id("u-", vId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var dimensional = DimensionalOps.typeNegateId(session, bodyTyper, vId, span);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		var b = bodyTyper.activeBuilder;
		vId = ConversionResolver.plainValueId(vId, bodyTyper, UnaryOperand(span));
		var dynamicResult = dynamicOperation1Id("neg", vId, TFloat, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var vt = b.exprTypeAt(vId);
		if (isSignedTypeParameter(vt)) {
			var mark = b.markExprs();
			b.pushExpr(vId);
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericUnary(0), argsStart, 1, vt, span);
		}
		if (!isNumeric(vt))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				"Numeric negation requires an Int, Int64, Float or Float32 operand", span);
		return b.emitUnary(KNegate, vId, vt, span);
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
			binding = new Scope(scope).define(temporary.name, heldType, span, true, null, false, null,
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

	function localAtColumnar(body:AstBody, id:AstExprId, scope:Scope):Null<LocalBinding>
		return switch body.exprKindAt(id) {
			case KVariable:
				var name = body.strings[body.exprArg0At(id)];
				bodyTyper.referenceBinding(name, body.exprSpanAt(id), name, scope);
			case KDeclaredVariable:
				scope.bindingOf(body.exprArg1At(id));
			case KTemporaryVariable:
				scope.bindingOfTemporary(body.decodeTemporaryAt(body.exprArg0At(id)));
			default: null;
		};

	function postfixIncrementId(body:AstBody, targetId:AstExprId, delta:Int, span:SourceSpan,
			scope:Scope):TypedExprId {
		// A static property is read and written through its accessors.
		if (isStaticPropertyId(body, targetId, scope))
			return rewrittenPostfixIncrementId(body.decodeExpression(targetId), delta, span, scope);
		var b = bodyTyper.activeBuilder;
		var typedTargetId = typeColumnarExpressionId(body, targetId, scope);
		var targetType = b.exprTypeAt(typedTargetId);
		if (sameType(targetType, TDynamic) || storesOtherThanNumber(storedTypeId(body, targetId, typedTargetId, scope)))
			return rewrittenPostfixIncrementId(body.decodeExpression(targetId), delta, span, scope,
				isInstanceFieldTargetId(b, typedTargetId) || isMemberAccessorId(body, targetId, scope));
		if (!sameType(targetType, TInt) && !sameType(targetType, TFloat)
			&& !targetType.match(TNativeScalar("f32"))
			&& !isSizedInteger(targetType))
			fail(DiagnosticCode.INCREMENT_TARGET, "Postfix increment requires a numeric target", span);
		var targetExprId = unwrapRepresentedFieldId(b, typedTargetId);
		var resultId:TypedExprId = switch b.exprKindAt(targetExprId) {
			case KLocal:
				b.emitPostfixLocalId(b.localAt(b.exprArg0At(targetExprId)), delta, targetType, span);
			case KCaptured if (isCellCapture(scope, b.stringAt(b.exprArg0At(targetExprId)))):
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
						return rewrittenPostfixIncrementId(body.decodeExpression(targetId), delta, span, scope, true);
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
					return rewrittenPostfixIncrementId(body.decodeExpression(targetId), delta, span, scope);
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
						if (name.indexOf(".") < 0 && localAtColumnar(body, targetId, scope) == null
							&& scope.receiverType() != null)
							{object: Variable("this", variableSpan), field: name};
						else if (name.lastIndexOf(".") > 0)
							{
								object: Variable(name.substring(0, name.lastIndexOf(".")), variableSpan),
								field: name.substring(name.lastIndexOf(".") + 1)
							};
						else
							null;
					default: null;
				};
				if (property != null && isAccessorProperty(property.object, property.field, scope))
					return rewrittenPostfixIncrementId(Member(property.object, property.field, span), delta, span,
						scope, true);
				fail(DiagnosticCode.INCREMENT_TARGET, "Postfix increment target is not assignable", span);
				TypedExprId.NONE;
		};
		if (body.exprKindAt(targetId) == KVariable) {
			var local = localAtColumnar(body, targetId, scope);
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
	function storedTypeId(body:AstBody, targetId:AstExprId, typedTargetId:TypedExprId, scope:Scope):CompilerType {
		if (body.exprKindAt(targetId) == KVariable) {
			var local = localAtColumnar(body, targetId, scope);
			if (local != null)
				return scope.declaredTypeOf(local);
		}
		var b = bodyTyper.activeBuilder;
		return switch b.exprKindAt(typedTargetId) {
			case KField:
				var objectId:TypedExprId = b.exprArg0At(typedTargetId);
				var name = b.stringAt(b.exprArg1At(typedTargetId));
				var field = session.representation.resolveField(b.exprTypeAt(objectId), name,
					b.exprSpanAt(typedTargetId));
				storesOtherThanNumber(field.physical) ? field.physical : field.semantic;
			// A field or element flow has narrowed reads as a cast of what it stores, and an erased generic field reads through an ABI cast.
			// Do not unwrap a cast on a dynamic getter call (e.g. structure accessor): its result type is the property's semantic type, not Dynamic storage.
			case KCast | KAbiCast | KParameterConversion:
				var inner:TypedExprId = b.exprArg0At(typedTargetId);
				b.exprKindAt(inner) == KClosureCall ? b.exprTypeAt(typedTargetId)
					: storedTypeId(body, targetId, inner, scope);
			case KParameterOperation:
				var unwrapped = unwrapRepresentedFieldId(b, typedTargetId);
				unwrapped != typedTargetId ? storedTypeId(body, targetId, unwrapped, scope)
					: b.exprTypeAt(typedTargetId);
			default: b.exprTypeAt(typedTargetId);
		};
	}

	/** Whether a place stored as `type` holds its number boxed, so that `++` and `--` read and write it as `target = target + 1`. */
	public static function storesOtherThanNumber(type:CompilerType):Bool
		return isNullableNumber(type) || FlowAnalysis.isDynamicStorage(type) || FlowAnalysis.isTypeParameter(type);

	/** A `Null<Int>` or `Null<Float>`, which `++` and `--` treat as the number, null as 0, as Haxe does. */
	public static function isNullableNumber(type:CompilerType):Bool
		return switch type {
			case TNullable(TInt | TFloat): true;
			default: false;
		};

	function isMemberAccessorId(body:AstBody, targetId:AstExprId, scope:Scope):Bool
		return switch body.exprKindAt(targetId) {
			case KMember:
				isAccessorProperty(body.decodeExpression(body.exprArg0At(targetId)),
					body.strings[body.exprArg1At(targetId)], scope);
			default: false;
		};

	/** Whether `targetId` names a static property with an accessor (`ClassProperties`): `count`, `Counter.count`. */
	function isStaticPropertyId(body:AstBody, targetId:AstExprId, scope:Scope):Bool {
		var place:Null<{owner:Null<String>, field:String}> = switch body.exprKindAt(targetId) {
			case KVariable:
				var name = body.strings[body.exprArg0At(targetId)];
				if (name.indexOf(".") < 0)
					localAtColumnar(body, targetId, scope) != null ? null : {
						owner: session.currentContext.lexicalOwner,
						field: name
					};
				else {
					var dot = name.lastIndexOf(".");
					{
						owner: classReference(Variable(name.substring(0, dot), body.exprSpanAt(targetId)), scope),
						field: name.substring(dot + 1)
					};
				}
			case KMember if (body.exprKindAt(body.exprArg0At(targetId)) == KVariable):
				{
					owner: classReference(body.decodeExpression(body.exprArg0At(targetId)), scope),
					field: body.strings[body.exprArg1At(targetId)]
				};
			default: null;
		};
		if (place == null || place.owner == null)
			return false;
		var found = bodyTyper.findStaticFieldNullable(place.owner, place.field);
		return found != null && (ClassProperties.staticAccessor(session, found.owner, place.field, true) != null
			|| ClassProperties.staticAccessor(session, found.owner, place.field, false) != null);
	}

	function typeReceiverId(object:AstExpression, scope:Scope):TypedExprId
		return switch object {
			case Variable(name, span, reference): bodyTyper.typeVariableExpressionId(name, span, reference, scope, null,
				null, false, true);
			default: bodyTyper.typeExpressionId(object, scope);
		};

	/** The class `object` names (`Counter`, `pack.Counter`), or null when it names a value or nothing. */
	function classReference(object:AstExpression, scope:Scope):Null<String> {
		var mark = session.checkpoint();
		try {
			var b = bodyTyper.activeBuilder,
				id = typeReceiverId(object, scope);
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
	function isAccessorProperty(object:AstExpression, field:String, scope:Scope):Bool {
		var mark = session.checkpoint();
		try {
			var b = bodyTyper.activeBuilder,
				id = typeReceiverId(object, scope),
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
	function rewrittenPostfixIncrementId(target:AstExpression, delta:Int, span:SourceSpan, scope:Scope,
			stabilize:Bool = false):TypedExprId {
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
		return bodyTyper.typeExpressionId(BlockExpression(statements, TemporaryVariable(old, span), span), scope);
	}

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
	 * `type` when a `HexBitsLiteral` there is the value its digits write, 2^31 to 2^32 - 1 (ADR 0024): an Int64, UInt32 or
	 * UInt64. Null where it stays the Int its bits are, as Haxe reads it.
	 */
	static function takesHexValue(type:CompilerType):Null<CompilerType>
		return sameType(type, TInt64) || TypeRelations.isUnsignedInteger(type) ? type : null;

	function unsignedHexLiteralId(value:Int, type:CompilerType, span:SourceSpan):TypedExprId {
		if (sameType(type, TNativeScalar("u32")))
			return bodyTyper.activeBuilder.emitIntLiteral(value, type, span);
		return typeInt64LiteralId(0, value, type, span);
	}

	function typeInt64LiteralId(high:Int, low:Int, expectedType:Null<CompilerType>, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (expectedType != null) {
			var expected = compiler.types.Monomorphs.follow(expectedType);
			switch expected {
				case TFloat:
					return b.emitFloatLiteral(int64ToFloat(haxe.Int64.make(high, low)), TFloat, span);
				case TNativeScalar("f32"):
					return b.emitFloatLiteral(int64ToFloat(haxe.Int64.make(high, low)), expected, span);
				case TNativeScalar("u32") if (high == 0):
					return b.emitIntLiteral(low, expected, span);
				case TNativeScalar("u64"):
					return b.emitCastId(b.emitInt64Literal(high, low, TInt64, span), expected, span);
				case TInt | TNativeScalar(_):
					throw new CompileError(new Diagnostic(DiagnosticCode.VALUE_CONVERSION,
						'Integer literal ${haxe.Int64.toStr(haxe.Int64.make(high, low))} is outside the 32-bit range of Int: it is an Int64',
						span));
				case _:
			}
		}
		return b.emitInt64Literal(high, low, TInt64, span);
	}

	/**
	 * Settles the type variables of an operator's operands: an empty one takes the other operand's type (both empty, Int, as
	 * Haxe's unify_int), and a filled one reads as the type it holds, as a recursive call's result does once a return fixed it
	 * or a map's value once a `set` did.
	 */
	function settleOperandsId(leftId:TypedExprId, rightId:TypedExprId):Void {
		var b = bodyTyper.activeBuilder;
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

	function arithmeticTypedId(leftId:TypedExprId, rightId:TypedExprId, scope:Scope, add:Bool, span:SourceSpan,
			expected:Null<CompilerType>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		settleOperandsId(leftId, rightId);
		var overloaded = callResolver.abstracts.typeAbstractOperator2Id(add ? "+" : "-", leftId, rightId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		if (expected != null && isNumeric(expected)) {
			if (b.exprTypeAt(leftId).match(TDynamic))
				leftId = bodyTyper.coerceId(leftId, expected, "arithmetic operand",
					DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
			if (b.exprTypeAt(rightId).match(TDynamic))
				rightId = bodyTyper.coerceId(rightId, expected, "arithmetic operand",
					DiagnosticCode.OPERATOR_OR_STRING_CONVERSION);
		}
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		if (lt.match(TNever) && isNumeric(rt)) {
			leftId = bodyTyper.coerceId(leftId, rt, "arithmetic operand");
			lt = b.exprTypeAt(leftId);
		}
		if (rt.match(TNever) && isNumeric(lt)) {
			rightId = bodyTyper.coerceId(rightId, lt, "arithmetic operand");
			rt = b.exprTypeAt(rightId);
		}
		if (add && (isStringOperand(lt) || isStringOperand(rt))) {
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
		var dynamicResult = dynamicOperation2Id(add ? "add" : "sub", leftId, rightId, add ? TDynamic : TFloat, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var paramOp = numericParamBinaryId(leftId, rightId, add ? 0 : 1, span);
		if (paramOp != TypedExprId.NONE)
			return paramOp;
		if (!isNumeric(b.exprTypeAt(leftId)) || !isNumeric(b.exprTypeAt(rightId)))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Arithmetic requires matching numeric operands", span);
		var promoted = promoteNumericOperandsId(leftId, rightId, span);
		return b.emitBinary(add ? KAdd : KSub, promoted.leftId, promoted.rightId, promoted.type, span);
	}

	function numericTypedId(leftId:TypedExprId, rightId:TypedExprId, scope:Scope, operation:Int,
			span:SourceSpan, ?expected:CompilerType):TypedExprId {
		var b = bodyTyper.activeBuilder;
		settleOperandsId(leftId, rightId);
		var overloaded = callResolver.abstracts.typeAbstractOperator2Id(operation == 2 ? "*" : "/", leftId, rightId,
			span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var dimensional = DimensionalOps.typeMulDivId(session, bodyTyper, leftId, rightId, operation == 2, span,
			expected);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		leftId = ConversionResolver.plainValueId(leftId, bodyTyper, Operand(span));
		rightId = ConversionResolver.plainValueId(rightId, bodyTyper, Operand(span));
		var dynamicResult = dynamicOperation2Id(operation == 2 ? "mul" : "div", leftId, rightId, TFloat, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var paramOp = numericParamBinaryId(leftId, rightId, operation == 2 ? 2 : 3, span);
		if (paramOp != TypedExprId.NONE)
			return paramOp;
		if (!isNumeric(b.exprTypeAt(leftId)) || !isNumeric(b.exprTypeAt(rightId)))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Arithmetic requires matching numeric operands", span);
		var promoted = promoteNumericOperandsId(leftId, rightId, span, operation != 2);
		return b.emitBinary(operation == 2 ? KMul : KDiv, promoted.leftId, promoted.rightId, promoted.type, span);
	}

	function moduloTypedId(leftId:TypedExprId, rightId:TypedExprId, scope:Scope, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		settleOperandsId(leftId, rightId);
		var overloaded = callResolver.abstracts.typeAbstractOperator2Id("%", leftId, rightId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		leftId = ConversionResolver.plainValueId(leftId, bodyTyper, Operand(span));
		rightId = ConversionResolver.plainValueId(rightId, bodyTyper, Operand(span));
		var dynamicResult = dynamicOperation2Id("mod", leftId, rightId, TFloat, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var paramOp = numericParamBinaryId(leftId, rightId, 4, span);
		if (paramOp != TypedExprId.NONE)
			return paramOp;
		if (!isNumeric(b.exprTypeAt(leftId)) || !isNumeric(b.exprTypeAt(rightId)))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Modulo requires matching numeric operands", span);
		var promoted = promoteNumericOperandsId(leftId, rightId, span);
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

	function bitwiseTypedId(leftId:TypedExprId, rightId:TypedExprId, scope:Scope, operation:Int,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		settleOperandsId(leftId, rightId);
		var opSymbol = switch operation {
			case 0: "&";
			case 1: "^";
			case 2: "|";
			case 3: "<<";
			case 4: ">>";
			default: ">>>";
		};
		var overloaded = callResolver.abstracts.typeAbstractOperator2Id(opSymbol, leftId, rightId, span, scope);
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
		var dynamicResult = dynamicOperation2Id(dynName, leftId, rightId, TInt, span);
		if (dynamicResult != TypedExprId.NONE)
			return dynamicResult;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftNumeric = numericRepresentation(lt),
			rightNumeric = numericRepresentation(rt);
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
			if (isIntegerTypeParameter(lt)) {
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
		if (operation == 1 && isIntegerTypeParameter(lt) && b.exprKindAt(rightId) == KIntLiteral
			&& b.exprArg0At(rightId) == -1) {
			var mark = b.markExprs();
			b.pushExpr(leftId);
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericUnary(1), argsStart, 1, lt, span);
		}
		var intParamOp = integerParamBinaryId(leftId, rightId, 5 + operation, span);
		if (intParamOp != TypedExprId.NONE)
			return intParamOp;
		if (!isIntegerOperand(lt) || !isIntegerOperand(rt))
			fail(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION, "Bitwise operators require integer operands", span);
		var sizedLiteralOperand = isSizedInteger(lt) ? sizedLiteralId(rightId, lt) : TypedExprId.NONE;
		if (sizedLiteralOperand != TypedExprId.NONE) {
			rightId = sizedLiteralOperand;
			rt = b.exprTypeAt(rightId);
		} else {
			sizedLiteralOperand = isSizedInteger(rt) ? sizedLiteralId(leftId, rt) : TypedExprId.NONE;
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

	function comparisonTypedId(leftId:TypedExprId, rightId:TypedExprId, scope:Scope, operation:Int, span:SourceSpan,
			symbol:Null<String>, reversed:Bool):TypedExprId {
		settleOperandsId(leftId, rightId);
		var operatorSymbol = symbol != null ? symbol : operation == 0 ? "<" : operation == 1 ? "<=" : "==";
		var overloaded = callResolver.abstracts.typeAbstractOperator2Id(operatorSymbol, leftId, rightId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var dimensional = DimensionalOps.typeComparisonId(session, bodyTyper, leftId, rightId, operation, reversed,
			false, span);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		return compareTypedId(leftId, rightId, operation, span, reversed, scope);
	}

	function notEqualTypedId(leftId:TypedExprId, rightId:TypedExprId, scope:Scope, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		settleOperandsId(leftId, rightId);
		var overloaded = callResolver.abstracts.typeAbstractOperator2Id("!=", leftId, rightId, span, scope);
		if (overloaded != TypedExprId.NONE)
			return overloaded;
		var dimensional = DimensionalOps.typeComparisonId(session, bodyTyper, leftId, rightId, 2, false, true, span);
		if (dimensional != TypedExprId.NONE)
			return dimensional;
		return b.emitUnary(KNot, compareTypedId(leftId, rightId, 2, span, false, scope), TBool, span);
	}

	function compareTypedId(leftId:TypedExprId, rightId:TypedExprId, operation:Int, span:SourceSpan, reversed:Bool,
			?scope:Scope):TypedExprId {
		if (operation == 2) {
			rejectEqualsOfItself(leftId, rightId, span);
			var test = constructorComparisonId(leftId, rightId, span, scope);
			if (test != TypedExprId.NONE)
				return test;
		} else {
			leftId = ConversionResolver.plainValueId(leftId, bodyTyper, Operand(span));
			rightId = ConversionResolver.plainValueId(rightId, bodyTyper, Operand(span));
		}
		var resultId = compareOperandsId(leftId, rightId, operation, span, reversed);
		return operation == 2 ? enumValueComparisonId(resultId) : resultId;
	}

	/** `==` on a struct calls its `equals`, so `this == other` inside that `equals` would call it again without end. */
	function rejectEqualsOfItself(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan):Void {
		var b = bodyTyper.activeBuilder,
			receiverId = isReceiverId(leftId) ? leftId : isReceiverId(rightId) ? rightId : TypedExprId.NONE;
		if (receiverId == TypedExprId.NONE
			|| !StringTools.endsWith(session.currentContext.sourceFunctionName, ".equals"))
			return;
		var type = b.exprTypeAt(receiverId);
		if (session.relations.isStruct(type) && usesOperatorEquality(type))
			throw new CompileError(new Diagnostic(DiagnosticCode.LOGIC_OR_COMPARISON,
				'`==` on ${SemanticSignature.display(type)} calls its equals, so comparing `this` with `==` inside it never returns: compare the fields',
				span));
	}

	function isReceiverId(id:TypedExprId):Bool {
		var b = bodyTyper.activeBuilder;
		return b.exprKindAt(id) == KLocal && b.localAt(b.exprArg0At(id)) == TypedLocal.RECEIVER;
	}

	function enumValueComparisonId(comparisonId:TypedExprId):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (b.exprKindAt(comparisonId) != KEqual)
			return comparisonId;
		var leftId:TypedExprId = b.exprArg0At(comparisonId);
		var rightId:TypedExprId = b.exprArg1At(comparisonId);
		if (isNullOperandId(leftId) || isNullOperandId(rightId))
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

	function constructorComparisonId(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan,
			scope:Null<Scope>):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var literal = knownConstructorId(rightId, scope), otherId = leftId;
		if (literal < 0) {
			literal = knownConstructorId(leftId, scope);
			otherId = rightId;
		}
		var id = enumIdOf(b.exprTypeAt(otherId));
		if (literal < 0 || id == null || id != enumIdOf(b.exprTypeAt(otherId == leftId ? rightId : leftId)))
			return TypedExprId.NONE;
		var declaration = session.enumDecls.getById(id.symbol);
		if (declaration == null)
			return TypedExprId.NONE;
		for (constructor in declaration.cases)
			if (constructor.params.length > 0)
				return constructorTestId(otherId, literal, span);
		return TypedExprId.NONE;
	}

	function constructorTestId(valueId:TypedExprId, index:Int, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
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
			var name = new TypedLocal(session.temporaryName('$' + 'constructor-test:'));
			stmtId = b.emitVarId(name, valueId, span);
			hasStmt = true;
			heldId = b.emitLocal(name, vt, span);
		}
		var absent = compareOperandsId(heldId, b.emitNullLiteral(TNull, span), 2, span, false),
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

	function knownConstructorId(id:TypedExprId, scope:Null<Scope>):Int {
		var b = bodyTyper.activeBuilder;
		return switch b.exprKindAt(id) {
			case KEnumLiteral: b.exprArg1At(id);
			case KEnumConstruct if (b.exprAuxAt(id) < 0): b.exprArg1At(id);
			case KLocal if (scope != null): scope.knownConstructor(b.localAt(b.exprArg0At(id)));
			case KStaticField: callResolver.enums.staticFinalConstructor(b.stringAt(b.exprArg0At(id)),
				b.stringAt(b.exprArg1At(id)));
			default: -1;
		};
	}

	function isNullOperandId(id:TypedExprId):Bool {
		var b = bodyTyper.activeBuilder;
		if (b.exprTypeAt(id).match(TNull))
			return true;
		return switch b.exprKindAt(id) {
			case KNullLiteral: true;
			case KNullableWrap | KCast | KParameterConversion: isNullOperandId(b.exprArg0At(id));
			case KParameterOperation if (b.exprAuxAt(id) == 1):
				var op = b.exprParamOpAt(id);
				op != null && op.match(Represented(_)) && isNullOperandId(b.poolAt(b.exprArg1At(id)));
			default: false;
		};
	}

	function abstractEqualityOperandId(operandId:TypedExprId):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var nullable = false, type = b.exprTypeAt(operandId);
		switch type {
			case TNullable(element):
				nullable = true;
				type = element;
			default:
		}
		return switch type {
			case TAbstract(name, _, representation) if (!session.declarations.enumAbstracts.existsById(name.symbol)):
				switch representation {
					case TInt | TInt64 | TFloat | TBool | TString | TNativeScalar(_): TypedExprId.NONE;
					default: b.emitCastId(operandId, nullable ? TNullable(representation) : representation,
						b.exprSpanAt(operandId));
				}
			default: TypedExprId.NONE;
		};
	}

	function equalAsId(type:CompilerType, leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		if (DeclaredConformance.isEquatableInterface(session, type)) {
			var helper = ValueEqualityGenerator.requestName(session, type, span);
			var mark = b.markExprs();
			b.pushExpr(leftId);
			b.pushExpr(rightId);
			var argsStart = b.commitExprs(mark);
			return b.emitCallIds(helper, argsStart, 2, TBool, span);
		}
		return b.emitBinary(KEqual, leftId, rightId, TBool, span);
	}

	function compareOperandsId(leftId:TypedExprId, rightId:TypedExprId, operation:Int, span:SourceSpan,
			reversed:Bool):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		if (operation == 2 && TypeRelations.equals(lt, rt)) {
			var leftValue = abstractEqualityOperandId(leftId),
				rightValue = abstractEqualityOperandId(rightId);
			if (leftValue != TypedExprId.NONE && rightValue != TypedExprId.NONE)
				return compareOperandsId(leftValue, rightValue, operation, span, reversed);
		}
		if (operation == 2 && !isNullOperandId(leftId) && !isNullOperandId(rightId)) {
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
		if (operation == 2 && ((sameType(lt, TNull) && !isNullable(rt) && !rt.match(TNull)
			&& !TypeRelations.isReference(rt)) || (sameType(rt, TNull) && !isNullable(lt) && !lt.match(TNull)
			&& !TypeRelations.isReference(lt))))
			return b.emitBoolLiteral(false, TBool, span);
		if (operation == 2 && ((sameType(lt, TNull) && session.relations.isStruct(rt))
			|| (sameType(rt, TNull) && session.relations.isStruct(lt))))
			return b.emitBoolLiteral(false, TBool, span);
		if (operation == 2) {
			if (sameType(lt, TNull) && isNullable(rt)) {
				leftId = bodyTyper.coerceId(leftId, rt, "null comparison");
				lt = b.exprTypeAt(leftId);
			} else if (sameType(rt, TNull) && isNullable(lt)) {
				rightId = bodyTyper.coerceId(rightId, lt, "null comparison");
				rt = b.exprTypeAt(rightId);
			}
		}
		if (operation == 2 && isNullable(lt) && TypeRelations.equals(lt, rt)) {
			var declaredNullable = switch lt {
				case TNullable(element): session.relations.isStruct(element) || usesOperatorEquality(element);
				default: false;
			};
			if ((session.relations.isNullableValueClass(lt) || declaredNullable) && !isNullOperandId(leftId)
				&& !isNullOperandId(rightId)) {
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
					if ((session.relations.isStruct(element) || usesOperatorEquality(element))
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
				case TNullable(element) if ((session.relations.isStruct(element) || usesOperatorEquality(element))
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
		if (operation == 2 && TypeRelations.equals(lt, rt) && usesOperatorEquality(lt)) {
			var helper = ValueEqualityGenerator.requestName(session, lt, span);
			var mark = b.markExprs();
			b.pushExpr(leftId);
			b.pushExpr(rightId);
			var argsStart = b.commitExprs(mark);
			return b.emitCallIds(helper, argsStart, 2, TBool, span);
		}
		if (operation == 2 && sameType(lt, TDynamic) != sameType(rt, TDynamic) && !isNullOperandId(leftId)
			&& !isNullOperandId(rightId)) {
			leftId = bodyTyper.coerceId(leftId, TDynamic, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			rightId = bodyTyper.coerceId(rightId, TDynamic, "equality comparison",
				DiagnosticCode.LOGIC_OR_COMPARISON);
			return b.emitBinary(KEqual, leftId, rightId, TBool, span);
		}
		if (operation == 2 && session.relations.isAssignable(lt, rt)) {
			leftId = bodyTyper.coerceId(leftId, rt, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			return equalAsId(rt, leftId, rightId, span);
		}
		if (operation == 2 && session.relations.isAssignable(rt, lt)) {
			rightId = bodyTyper.coerceId(rightId, lt, "equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
			return equalAsId(lt, leftId, rightId, span);
		}
		if (operation == 2) {
			// Either value as another type flow proved of it, where the ones they read as do not relate.
			var leftView = FlowAnalysis.convertibleViewId(b, leftId, rt, session.relations),
				rightView = leftView == leftId ? FlowAnalysis.convertibleViewId(b, rightId, lt,
					session.relations) : rightId;
			if (leftView != leftId || rightView != rightId)
				return compareOperandsId(leftView, rightView, operation, span, false);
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
			var widenedRight = widenToNullableNumericId(rightId, lt),
				widenedLeft = widenToNullableNumericId(leftId, rt);
			if (widenedRight != TypedExprId.NONE)
				return b.emitBinary(KEqual, leftId, widenedRight, TBool, span);
			if (widenedLeft != TypedExprId.NONE)
				return b.emitBinary(KEqual, widenedLeft, rightId, TBool, span);
		}
		var dynamicOrder = dynamicOperation2Id(operation == 0 ? "less" : "lessEqual", leftId, rightId, TBool, span,
			true);
		if (dynamicOrder != TypedExprId.NONE)
			return dynamicOrder;
		if (operation == 0 || operation == 1) {
			var paramOrder = numericParamOrderId(leftId, rightId, operation == 0 ? 11 : 12, span);
			if (paramOrder != TypedExprId.NONE)
				return paramOrder;
		}
		if (!isNumeric(lt) || !isNumeric(rt))
			fail(DiagnosticCode.LOGIC_OR_COMPARISON, "Comparison requires matching numeric operands", span);
		var promoted = promoteNumericOperandsId(leftId, rightId, span);
		return b.emitBinary(switch operation {
			case 0: KLess;
			case 1: KLessEqual;
			default: KEqual;
		}, promoted.leftId, promoted.rightId, TBool, span);
	}

	function widenToNullableNumericId(valueId:TypedExprId, other:CompilerType):TypedExprId {
		var inner = switch other {
			case TNullable(element): element;
			default: return TypedExprId.NONE;
		};
		var b = bodyTyper.activeBuilder;
		var literal = sizedLiteralId(valueId, inner);
		if (literal != TypedExprId.NONE)
			valueId = literal;
		else if (!session.relations.conversion(b.exprTypeAt(valueId), inner)
			.match(IntToFloat | IntToInt64 | Float32ToFloat | IntegerWidening))
			return TypedExprId.NONE;
		return bodyTyper.coerceId(bodyTyper.coerceId(valueId, inner, "numeric operand",
			DiagnosticCode.OPERATOR_OR_STRING_CONVERSION), other,
			"equality comparison", DiagnosticCode.LOGIC_OR_COMPARISON);
	}

	function promoteNumericOperandsId(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan,
			forceFloat:Bool = false):{
				leftId:TypedExprId,
				rightId:TypedExprId,
				type:CompilerType
			} {
		var b = bodyTyper.activeBuilder;
		var leftNumeric = numericRepresentation(b.exprTypeAt(leftId)),
			rightNumeric = numericRepresentation(b.exprTypeAt(rightId));
		if (leftNumeric == null || rightNumeric == null)
			throw new CompileError(new Diagnostic(DiagnosticCode.OPERATOR_OR_STRING_CONVERSION,
				"Arithmetic requires numeric operands", span));
		var leftType:CompilerType = leftNumeric,
			rightType:CompilerType = rightNumeric;
		if (!sameType(leftType, rightType)) {
			var literal = sizedLiteralId(rightId, leftType);
			if (literal != TypedExprId.NONE) {
				rightId = literal;
				rightType = leftType;
			} else {
				literal = sizedLiteralId(leftId, rightType);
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

	function sizedLiteralId(valueId:TypedExprId, type:CompilerType):TypedExprId {
		if (type.match(TNativeScalar("f32")))
			return float32LiteralId(valueId);
		var number = integerLiteralValueId(valueId);
		if (!isSizedInteger(type) || number == null)
			return TypedExprId.NONE;
		var b = bodyTyper.activeBuilder;
		return !literalFits(number, type) ? TypedExprId.NONE : b.emitIntLiteral(number, type, b.exprSpanAt(valueId));
	}

	function integerLiteralValueId(valueId:TypedExprId):Null<Int> {
		var b = bodyTyper.activeBuilder;
		return switch b.exprKindAt(valueId) {
			case KIntLiteral: b.exprArg0At(valueId);
			case KNegate:
				var number = integerLiteralValueId(b.exprArg0At(valueId));
				number == null ? null : -number;
			default: null;
		};
	}

	function float32LiteralId(valueId:TypedExprId):TypedExprId {
		var b = bodyTyper.activeBuilder;
		return switch b.exprKindAt(valueId) {
			case KIntLiteral: b.emitFloatLiteral(b.exprArg0At(valueId), TNativeScalar("f32"), b.exprSpanAt(valueId));
			case KFloatLiteral: b.emitFloatLiteral(b.floatAt(b.exprArg0At(valueId)), TNativeScalar("f32"),
				b.exprSpanAt(valueId));
			case KNegate:
				var literal = float32LiteralId(b.exprArg0At(valueId));
				literal == TypedExprId.NONE ? TypedExprId.NONE : b.emitUnary(KNegate, literal,
					b.exprTypeAt(literal), b.exprSpanAt(valueId));
			default: TypedExprId.NONE;
		};
	}

	/** `value` as the nearest Float, from its halves: both compilers' Int64 have `high` and `low`. */
	static function int64ToFloat(value:haxe.Int64):Float {
		var low = value.low;
		return value.high * 4294967296.0 + (low < 0 ? low + 4294967296.0 : low);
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
	public function compareKnownValuesId(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan):TypedExprId {
		var overloaded = callResolver.abstracts.typeAbstractOperator2Id("==", leftId, rightId, span, new Scope());
		return overloaded != TypedExprId.NONE ? overloaded : compareTypedId(leftId, rightId, 2, span, false);
	}

	/** The enum a plain or nullable enum type names, or null for any other type (an abstract over an enum included). */
	static function enumIdOf(type:CompilerType):Null<DeclarationId>
		return switch type {
			case TInstance(NominalKind.Enum, name, _): name;
			case TNullable(TInstance(NominalKind.Enum, name, _)): name;
			default: null;
		};

	function usesOperatorEquality(type:CompilerType):Bool
		return switch type {
			case TArray(_) | TAnonymous(_, _): false;
			default: DeclaredConformance.usesEquality(session, type);
		};

	/** `leftId == rightId`, one of them null, as the elaboration pass makes it for a type parameter's value at its representation. */
	public function nullComparisonId(leftId:TypedExprId, rightId:TypedExprId, span:SourceSpan):TypedExprId
		return compareOperandsId(leftId, rightId, 2, span, false);

	function isNumericTypeParameter(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _):
				session.relations.satisfiesConstraint(type, CompilerTypes.NUMERIC_INTERFACE);
			default: false;
		};

	function isSignedTypeParameter(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _):
				session.relations.satisfiesConstraint(type, CompilerTypes.SIGNED_INTERFACE);
			default: false;
		};

	function isIntegerTypeParameter(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _):
				session.relations.satisfiesConstraint(type, CompilerTypes.INTEGER_INTERFACE);
			default: false;
		};

	function isFloatingTypeParameter(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _):
				session.relations.satisfiesConstraint(type, CompilerTypes.FLOATING_INTERFACE);
			default: false;
		};

	function numericParamLiteralId(valueId:TypedExprId, paramType:CompilerType):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var span = b.exprSpanAt(valueId);
		return switch b.exprKindAt(valueId) {
			case KIntLiteral:
				var mark = b.markExprs();
				var argsStart = b.commitExprs(mark);
				b.emitParameterOperationIds(NumericIntLiteral(b.exprArg0At(valueId), paramType), argsStart, 0,
					paramType, span);
			case KFloatLiteral if (isFloatingTypeParameter(paramType)):
				var mark = b.markExprs();
				var argsStart = b.commitExprs(mark);
				b.emitParameterOperationIds(NumericFloatLiteral(b.floatAt(b.exprArg0At(valueId)), paramType),
					argsStart, 0, paramType, span);
			case KNegate if (isSignedTypeParameter(paramType)):
				var inner = numericParamLiteralId(b.exprArg0At(valueId), paramType);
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

	function numericParamBinaryId(leftId:TypedExprId, rightId:TypedExprId, op:Int, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftParam = isNumericTypeParameter(lt), rightParam = isNumericTypeParameter(rt);
		if (!leftParam && !rightParam)
			return TypedExprId.NONE;
		if (!sameType(lt, rt)) {
			if (leftParam) {
				var lit = numericParamLiteralId(rightId, lt);
				if (lit != TypedExprId.NONE) {
					rightId = lit;
					rt = lt;
				}
			} else if (rightParam) {
				var lit = numericParamLiteralId(leftId, rt);
				if (lit != TypedExprId.NONE) {
					leftId = lit;
					lt = rt;
				}
			}
		}
		if (!sameType(lt, rt) || !isNumericTypeParameter(lt))
			return TypedExprId.NONE;
		var mark = b.markExprs();
		b.pushExpr(leftId);
		b.pushExpr(rightId);
		var argsStart = b.commitExprs(mark);
		return b.emitParameterOperationIds(NumericBinary(op), argsStart, 2, lt, span);
	}

	function integerParamBinaryId(leftId:TypedExprId, rightId:TypedExprId, op:Int, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftParam = isIntegerTypeParameter(lt), rightParam = isIntegerTypeParameter(rt);
		if (!leftParam && !rightParam)
			return TypedExprId.NONE;
		if (!sameType(lt, rt)) {
			if (leftParam) {
				var lit = numericParamLiteralId(rightId, lt);
				if (lit != TypedExprId.NONE) {
					rightId = lit;
					rt = lt;
				}
			} else if (rightParam) {
				var lit = numericParamLiteralId(leftId, rt);
				if (lit != TypedExprId.NONE) {
					leftId = lit;
					lt = rt;
				}
			}
		}
		if (!sameType(lt, rt) || !isIntegerTypeParameter(lt))
			return TypedExprId.NONE;
		var mark = b.markExprs();
		b.pushExpr(leftId);
		b.pushExpr(rightId);
		var argsStart = b.commitExprs(mark);
		return b.emitParameterOperationIds(NumericBinary(op), argsStart, 2, lt, span);
	}

	function numericParamOrderId(leftId:TypedExprId, rightId:TypedExprId, op:Int, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
		var lt = b.exprTypeAt(leftId), rt = b.exprTypeAt(rightId);
		var leftParam = isNumericTypeParameter(lt), rightParam = isNumericTypeParameter(rt);
		if (!leftParam && !rightParam)
			return TypedExprId.NONE;
		if (!sameType(lt, rt)) {
			if (leftParam) {
				var lit = numericParamLiteralId(rightId, lt);
				if (lit != TypedExprId.NONE) {
					rightId = lit;
					rt = lt;
				}
			} else if (rightParam) {
				var lit = numericParamLiteralId(leftId, rt);
				if (lit != TypedExprId.NONE) {
					leftId = lit;
					lt = rt;
				}
			}
		}
		if (!sameType(lt, rt) || !isNumericTypeParameter(lt))
			return TypedExprId.NONE;
		var mark = b.markExprs();
		b.pushExpr(leftId);
		b.pushExpr(rightId);
		var argsStart = b.commitExprs(mark);
		return b.emitParameterOperationIds(NumericBinary(op), argsStart, 2, TBool, span);
	}

	public function elaborateNumericBinaryId(op:Int, leftId:TypedExprId, rightId:TypedExprId,
			span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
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
			case 4: moduloTypedId(leftId, rightId, new Scope(), span);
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

	public function elaborateNumericUnaryId(op:Int, valueId:TypedExprId, span:SourceSpan):TypedExprId {
		var b = bodyTyper.activeBuilder;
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

	public function elaborateNumericIntLiteralId(value:Int, target:CompilerType,
			span:SourceSpan):TypedExprId {
		target = compiler.types.Monomorphs.follow(target);
		var b = bodyTyper.activeBuilder;
		if (isTypeParameter(target)) {
			var mark = b.markExprs();
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericIntLiteral(value, target), argsStart, 0, target, span);
		}
		if (target.match(TFloat))
			return b.emitFloatLiteral(value, TFloat, span);
		return emitIntLiteralId(value, target, span);
	}

	public function elaborateNumericFloatLiteralId(value:Float, target:CompilerType,
			span:SourceSpan):TypedExprId {
		target = compiler.types.Monomorphs.follow(target);
		var b = bodyTyper.activeBuilder;
		if (isTypeParameter(target)) {
			var mark = b.markExprs();
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericFloatLiteral(value, target), argsStart, 0, target, span);
		}
		return emitFloatLiteralId(value, target, span);
	}

	static function isTypeParameter(type:CompilerType):Bool
		return switch compiler.types.Monomorphs.follow(type) {
			case TTypeParameter(_, _): true;
			default: false;
		};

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

	function isStringConvertible(type:CompilerType):Bool
		return StringConversion.isStringConvertible(session, type);

	/** A `+` with an operand of this type concatenates: a String, or a nullable one. */
	function isStringOperand(type:CompilerType):Bool
		return switch type {
			case TNullable(inner): isStringConvertible(inner);
			default: isStringConvertible(type);
		};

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

	static function isNullable(type:CompilerType):Bool
		return switch type {
			case TNullable(_): true;
			default: false;
		};

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
