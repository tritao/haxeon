package compiler.types.typing;

import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.InternalError;
import compiler.core.Source.SourceSpan;
import compiler.core.StdlibNames;
import compiler.semantic.SemanticSignature;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstStatement;
import compiler.syntax.Ast.AstType;
import compiler.syntax.Ast.TemporaryLocal;
import compiler.syntax.AstBody;
import compiler.syntax.AstBody.AstExprId;
import compiler.types.CompilerTypes;
import compiler.types.IterationProtocol;
import compiler.types.Type.AnonymousField;
import compiler.types.Type.CompilerType;
import compiler.types.Type.NominalKind;
import compiler.types.TypeRelations;
import compiler.types.TypedAst.TypedLocal;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;
import compiler.types.TypedBody.TypedStmtId;
import compiler.types.analysis.AstScan;
import compiler.types.analysis.BindingWalker;
import compiler.types.analysis.FlowAnalysis;
import compiler.types.analysis.Scope;
import compiler.types.analysis.Scope.LocalBinding;
import compiler.types.typing.calls.BuiltinMethodCalls;

/** Scalar, array, map, and object literals, object initializers, record updates, and comprehensions for `ExpressionTyper`. */
@:allow(compiler.types.typing)
class ExpressionLiteralTyper {
	static inline function unwrapLiteralExpected(expectedType:Null<CompilerType>):Null<CompilerType>
		return switch expectedType {
			case TNullable(element = TNativeScalar(_) | TInt64): element;
			default: expectedType;
		};

	static function emitIntLiteralId(typer:ExpressionTyper, value:Int, expectedType:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var litExpected = unwrapLiteralExpected(expectedType);
		if (litExpected != null && ExpressionOperatorTyper.isNumericTypeParameter(typer, litExpected)) {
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
		ExpressionOperatorTyper.requireFits(value, type, span);
		return b.emitIntLiteral(value, type, span);
	}

	static function emitHexBitsLiteralId(typer:ExpressionTyper, bits:Int, expectedType:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		var litExpected = unwrapLiteralExpected(expectedType);
		var wide = litExpected == null ? null : takesHexValue(compiler.types.Monomorphs.follow(litExpected));
		return wide != null ? unsignedHexLiteralId(typer, bits, wide, span) : emitIntLiteralId(typer, bits, litExpected,
			span);
	}

	static function emitInt64LiteralId(typer:ExpressionTyper, high:Int, low:Int, expectedType:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
		var litExpected = unwrapLiteralExpected(expectedType);
		if (litExpected == null || litExpected.match(TInt64))
			return b.emitInt64Literal(high, low, TInt64, span);
		return typeInt64LiteralId(typer, high, low, litExpected, span);
	}

	static function emitFloatLiteralId(typer:ExpressionTyper, value:Float, expectedType:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		var litExpected = unwrapLiteralExpected(expectedType);
		if (litExpected != null && ExpressionOperatorTyper.isFloatingTypeParameter(typer, litExpected)) {
			var b = typer.bodyTyper.activeBuilder;
			var mark = b.markExprs();
			var argsStart = b.commitExprs(mark);
			return b.emitParameterOperationIds(NumericFloatLiteral(value, litExpected), argsStart, 0, litExpected,
				span);
		}
		var type = if (litExpected == null) TFloat else switch litExpected {
			case TNativeScalar("f32"): litExpected;
			case _: TFloat;
		};
		return typer.bodyTyper.activeBuilder.emitFloatLiteral(value, type, span);
	}

	/**
	 * `type` when a `HexBitsLiteral` there is the value its digits write, 2^31 to 2^32 - 1 (ADR 0024): an Int64, UInt32 or
	 * UInt64. Null where it stays the Int its bits are, as Haxe reads it.
	 */
	static function takesHexValue(type:CompilerType):Null<CompilerType>
		return TypeRelations.equals(type, TInt64) || TypeRelations.isUnsignedInteger(type) ? type : null;

	static function unsignedHexLiteralId(typer:ExpressionTyper, value:Int, type:CompilerType,
			span:SourceSpan):TypedExprId {
		if (TypeRelations.equals(type, TNativeScalar("u32")))
			return typer.bodyTyper.activeBuilder.emitIntLiteral(value, type, span);
		return typeInt64LiteralId(typer, 0, value, type, span);
	}

	static function typeInt64LiteralId(typer:ExpressionTyper, high:Int, low:Int, expectedType:Null<CompilerType>,
			span:SourceSpan):TypedExprId {
		var b = typer.bodyTyper.activeBuilder;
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

	/** `value` as the nearest Float, from its halves: both compilers' Int64 have `high` and `low`. */
	static function int64ToFloat(value:haxe.Int64):Float {
		var low = value.low;
		return value.high * 4294967296.0 + (low < 0 ? low + 4294967296.0 : low);
	}

	/**
	 * Whether the object literal at `id` fits `type`, the structure joined from the array elements or the branch before it (any other
	 * expression fits): the same fields, an optional one of `type` left out, a nested literal fitting its field's type. A literal that
	 * fits is typed against `type`; one that does not is typed alone, and the join takes the fields both have, as Haxe's `unify_min`
	 * does for `[{a: 1}, {a: 2, b: 3}]` (STRUCTURE_VALUES.md, slice 4).
	 */
	static function objectLiteralFits(body:AstBody, id:AstExprId, type:Null<CompilerType>):Bool {
		if (type == null || body.exprKindAt(id) != KObjectLiteral)
			return true;
		var fields = ExpressionTyper.anonymousFields(switch compiler.types.Monomorphs.follow(type) {
			case TNullable(element): compiler.types.Monomorphs.follow(element);
			case other: other;
		});
		if (fields == null)
			return true;
		var start = body.exprArg0At(id), count = body.exprArg1At(id), required = 0;
		for (index in 0...count) {
			var field = ExpressionTyper.anonymousField(fields, body.strings[body.poolAt(start + index * 3)]);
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

	static function typeColumnarArrayLiteralId(typer:ExpressionTyper, body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		var startSrc = body.exprArg0At(id), countSrc = body.exprArg1At(id), span = body.exprSpanAt(id);
		if (expectedType == null && countSrc == 0 && session.currentContext.asyncResultArrayType != null) {
			var reason = span.generatedReason;
			if (reason != null && StringTools.startsWith(reason, "async:resultSlot:"))
				expectedType = session.currentContext.asyncResultArrayType;
		}
		var expectedMap = mapExpectation(typer, expectedType);
		if (countSrc == 0 && expectedMap != null) {
			DeclaredConformance.requireMapRuntime(session, expectedMap.key, expectedMap.value, span);
			return b.emitMapLiteralIds(0, 0, CompilerTypes.map(expectedMap.key, expectedMap.value), span);
		}
		// In a Dynamic context the literal is an Array<Dynamic>, its elements typed as Dynamic, as Haxe types it: on HashLink
		// `var a:Dynamic = [1, 2]` holds Dynamic elements, so `a[4] = 5` leaves nulls and `a[0] = "x"` stores a String.
		var dynamicContext = isDynamicExpectation(expectedType);
		var expectedElement = dynamicContext ? null : arrayElementExpectation(typer, expectedType);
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
			var vId = typer.typeColumnarExpressionId(body, elemSrc, scope, elemExpected);
			if (expectedElement == null && !dynamicContext) {
				var joined = elementType == null ? b.exprTypeAt(vId) : typer.commonResultType(elementType, vId,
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

	static function typeColumnarObjectLiteralId(typer:ExpressionTyper, body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		var startSrc = body.exprArg0At(id), countSrc = body.exprArg1At(id);
		var span = body.exprSpanAt(id);
		var objectExpected = objectLiteralExpectation(expectedType),
			expectedFields = ExpressionTyper.anonymousFields(objectExpected),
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
			var expectedField = ExpressionTyper.anonymousField(expectedFields, fieldName);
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
			var valId = typer.typeColumnarExpressionId(body, body.poolAt(base + 1), scope, fieldExpected);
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
			else if (isDynamic && mentionsOpenField(typer, inferred)) TDynamic;
			else TAnonymous(SemanticSignature.anonymousTypeName(inferred), inferred);
		} else
			resolvedResult = objectExpected;
		var typeName = switch resolvedResult {
			case TAnonymous(name, _): name;
			default: "";
		};
		if (isDynamic)
			session.runtimeDependencyTracker.record(session.currentContext.name, StdlibNames.DYNAMIC_OBJECT);
		typer.anonymousTypeRegistry.register(resolvedResult);
		var fieldValsStart = countSrc == 0 ? 0 : b.commitExprs(mark);
		return b.emitObjectLiteralIds(typeName, fieldNames, fieldValsStart, isDynamic,
			isDynamic ? TDynamic : resolvedResult, span);
	}

	static function typeColumnarMapLiteralId(typer:ExpressionTyper, body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		var startSrc = body.exprArg0At(id), countSrc = body.exprArg1At(id), span = body.exprSpanAt(id);
		var expected = mapExpectation(typer, expectedType),
			keyType = expected == null ? null : expected.key,
			valueType = expected == null ? null : expected.value;
		var mark = b.markExprs();
		for (i in 0...countSrc) {
			var kId = typer.typeColumnarExpressionId(body, body.poolAt(startSrc + i * 3), scope, keyType),
				vId = typer.typeColumnarExpressionId(body, body.poolAt(startSrc + i * 3 + 1), scope, valueType),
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

	static function finishNewArrayId(typer:ExpressionTyper, lenId:TypedExprId, element:AstType,
			span:SourceSpan):TypedExprId {
		var bodyTyper = typer.bodyTyper, b = bodyTyper.activeBuilder;
		if (!b.exprTypeAt(lenId).match(TInt))
			fail(DiagnosticCode.INDEX_OR_ITERATION, "Array length must be Int", b.exprSpanAt(lenId));
		var loweredElement = bodyTyper.lowerType(element, span);
		if (!(b.exprKindAt(lenId) == KIntLiteral && b.exprArg0At(lenId) == 0))
			typer.callResolver.builtinMethods.checkNewArrayElements(loweredElement, span);
		return b.emitNewArrayId(loweredElement, lenId, CompilerTypes.array(loweredElement), span);
	}

	static function emitNewMapId(typer:ExpressionTyper, key:AstType, value:AstType, span:SourceSpan):TypedExprId {
		var bodyTyper = typer.bodyTyper;
		var loweredKey = bodyTyper.lowerType(key, span),
			loweredValue = bodyTyper.lowerType(value, span);
		DeclaredConformance.requireMapRuntime(typer.session, loweredKey, loweredValue, span);
		return bodyTyper.activeBuilder.emitNewMapId(loweredKey, loweredValue,
			CompilerTypes.map(loweredKey, loweredValue), span);
	}

	static function typeColumnarObjectInitializerId(typer:ExpressionTyper, body:AstBody, id:AstExprId, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var session = typer.session, bodyTyper = typer.bodyTyper;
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
			return typer.typeColumnarExpressionId(body, targetId, scope, expectedType);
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
		var constructedId = typer.typeColumnarExpressionId(body, targetId, scope, targetExpected);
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
	static function typeColumnarRecordUpdateId(typer:ExpressionTyper, body:AstBody, id:AstExprId,
			scope:Scope):TypedExprId {
		var session = typer.session,
			b = typer.bodyTyper.activeBuilder,
			span = body.exprSpanAt(id),
			targetId = typer.typeColumnarExpressionId(body, body.exprArg0At(id), scope),
			targetSpan = b.exprSpanAt(targetId);
		if (session.nullSafety.active() && session.nullSafety.isNullableId(b, targetId))
			session.nullSafety.report("Cannot update a nullable value using `with`.", targetSpan);
		targetId = typer.typedValueId(BodyTyper.unwrapNullableId(b, targetId, session.relations));
		var type = compiler.types.Monomorphs.follow(b.exprTypeAt(targetId)),
			structure = ExpressionTyper.anonymousFields(type);
		if (structure == null && !session.relations.isValueClass(type))
			fail(DiagnosticCode.TYPE_CONSTRAINT,
				'`with` updates a struct or an anonymous structure, not ${SemanticSignature.display(type)}',
				targetSpan);
		rejectUpdatedFields(typer, body, id, type, structure);
		var held = session.numberedTemporary("__haxeon_with"),
			inner = new Scope(scope),
			binding = inner.define(held.name, type, span, true, null, false, null, held),
			mark = b.markStmts();
		if (structure == null)
			targetId = ValueCopy.bindId(session, b, targetId, type);
		b.pushStmt(b.emitVarId(binding.local, targetId, span));
		var resultId = structure == null
			? updatedStructId(typer, body, id, held, binding, type, inner)
			: updatedStructureId(typer, body, id, held, type, structure, inner);
		var count = b.stmtStack.length - mark,
			start = b.commitStmts(mark);
		scope.join([inner]);
		return b.emitBlockExpr(start, count, resultId, type, span);
	}

	/** Rejects a field written twice in the update `id` of a value of `type`, and one the type does not have. */
	static function rejectUpdatedFields(typer:ExpressionTyper, body:AstBody, id:AstExprId, type:CompilerType,
			structure:Null<Array<AnonymousField>>):Void {
		var start = body.exprArg1At(id), seen:Map<String, Bool> = [];
		for (index in 0...body.exprAuxAt(id)) {
			var name = body.strings[body.poolAt(start + index * 3)],
				fieldSpan = body.extraSpanAt(body.poolAt(start + index * 3 + 2));
			if (seen.exists(name))
				fail(DiagnosticCode.DUPLICATE_PARAMETER_OR_FIELD, 'Duplicate field "$name" in `with`', fieldSpan);
			seen.set(name, true);
			var known = structure != null
				? ExpressionTyper.anonymousField(structure, name) != null
				: ClassProperties.instanceField(typer.session, type, name) != null;
			if (!known)
				fail(DiagnosticCode.ASSIGNMENT_OR_BINDING,
					'${SemanticSignature.display(type)} has no field "$name" to update using `with`', fieldSpan);
			if (structure != null) {
				var updatedField = ExpressionTyper.anonymousField(structure, name);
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
	static function updatedStructId(typer:ExpressionTyper, body:AstBody, id:AstExprId,
			held:compiler.syntax.Ast.TemporaryLocal, binding:LocalBinding, type:CompilerType,
			scope:Scope):TypedExprId {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			b = bodyTyper.activeBuilder,
			start = body.exprArg1At(id),
			span = body.exprSpanAt(id);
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
				valueId = bodyTyper.coerceId(typer.typeColumnarExpressionId(body, valueSource, scope, expected),
					expected, 'field "$name"', DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(fieldSpan));
			valueId = session.nullSafety.guardLegacyToStrictFieldReceiverId(b, valueId, expected, type);
			valueId = session.representation.storedFieldId(b, type, name, valueId, fieldSpan);
			b.pushStmt(b.emitFieldAssignId(b.emitLocal(binding.local, type, fieldSpan), name, valueId, fieldSpan));
		}
		return b.emitLocal(binding.local, type, span);
	}

	/** The object literal the structure update `id` of `held` makes: the fields it keeps, then its values as written. */
	static function updatedStructureId(typer:ExpressionTyper, body:AstBody, id:AstExprId,
			held:compiler.syntax.Ast.TemporaryLocal, type:CompilerType, structure:Array<AnonymousField>,
			scope:Scope):TypedExprId {
		var bodyTyper = typer.bodyTyper,
			b = bodyTyper.activeBuilder,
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
				field = ExpressionTyper.anonymousField(structure, name);
			if (field == null)
				throw new InternalError('Updated field "$name" was not checked', span);
			var valueId = typer.typeColumnarExpressionId(body, body.poolAt(start + index * 3 + 1), scope, field.type);
			names.push(name);
			b.pushExpr(bodyTyper.coerceId(valueId, field.type, 'object field "$name"',
				DiagnosticCode.ASSIGNMENT_OR_BINDING, Assignment(b.exprSpanAt(valueId))));
		}
		typer.anonymousTypeRegistry.register(type);
		return b.emitObjectLiteralIds(switch type {
			case TAnonymous(name, _): name;
			default: "";
		}, names, names.length == 0 ? 0 : b.commitExprs(mark), false, type, span);
	}

	static function mentionsOpenField(typer:ExpressionTyper, fields:Array<AnonymousField>):Bool {
		for (field in fields)
			if (typer.session.monomorphs.mentionsOpen(field.type))
				return true;
		return false;
	}

	static function isDynamicExpectation(type:Null<CompilerType>):Bool
		return switch type {
			case TDynamic: true;
			case TNullable(element): isDynamicExpectation(element);
			default: false;
		};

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

	static function arrayElementExpectation(typer:ExpressionTyper, type:Null<CompilerType>,
			?visited:Array<String>):Null<CompilerType> {
		if (type == null)
			return null;
		if (visited == null) visited = [];
		return switch type {
			case TArray(element): element;
			case TNullable(element): arrayElementExpectation(typer, element, visited);
			case TAbstract(_, _, _):
				var key = SemanticSignature.type(type);
				if (visited.indexOf(key) >= 0) return null;
				visited.push(key);
				var representation = typer.session.declarations.conversions.expectedRepresentation(type);
				representation == null ? null : arrayElementExpectation(typer, representation, visited);
			default: null;
		};
	}

	/** The key and value types a map literal takes from `type`: a map's, or those of the map an abstract converts `from`. */
	static function mapExpectation(typer:ExpressionTyper, type:Null<CompilerType>,
			?visited:Array<String>):Null<{
				key:CompilerType,
				value:CompilerType
			}> {
		if (type == null)
			return null;
		if (visited == null) visited = [];
		return switch type {
			case TMap(key, value): {key: key, value: value};
			case TNullable(element): mapExpectation(typer, element, visited);
			case TAbstract(_, _, _):
				var key = SemanticSignature.type(type);
				if (visited.indexOf(key) >= 0) return null;
				visited.push(key);
				var representation = typer.session.declarations.conversions.expectedRepresentation(type);
				representation == null ? null : mapExpectation(typer, representation, visited);
			default: null;
		};
	}

	/** The id of the binding a comprehension defined for `name`, which it must have. */
	static function definedLocal(binding:Null<LocalBinding>, name:String):TypedLocal {
		if (binding == null)
			throw new InternalError('Missing binding for local "$name"');
		return binding.local;
	}

	/** `0...held.length`, the indices of the array or span a loop holds. */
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
	static function keyValueComprehensionId(typer:ExpressionTyper, keyName:String, keySpan:SourceSpan, valueName:String,
			valueSpan:SourceSpan, iterable:AstExpression, typedIterableId:TypedExprId, span:SourceSpan, scope:Scope,
			expectedType:Null<CompilerType>,
			make:(AstExpression, String, Array<AstStatement>) -> AstExpression):TypedExprId {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			b = bodyTyper.activeBuilder,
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

	static function typeArrayComprehensionId(typer:ExpressionTyper, keyName:String, valueName:Null<String>,
			iterable:AstExpression, predicate:Null<AstExpression>, value:AstExpression, flattened:Bool,
			span:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			b = bodyTyper.activeBuilder,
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
			return typeArrayComprehensionId(typer, keyName, valueName, call, predicate, value, flattened, span, keySpan,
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
			var entriesId = keyValueComprehensionId(typer, keyName, keySpan, valueName,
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
		var expectedElement = arrayElementExpectation(typer, expectedType),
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
			return structuralComprehensionId(typer, typedIterableId, keyBinding.local, typedConditionId, appendStmt,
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

	static function typeMapComprehensionId(typer:ExpressionTyper, keyName:String, valueName:Null<String>,
			iterable:AstExpression, predicate:Null<AstExpression>, key:AstExpression, value:AstExpression,
			span:SourceSpan, keySpan:SourceSpan, valueSpan:Null<SourceSpan>, scope:Scope,
			expectedType:Null<CompilerType>):TypedExprId {
		var session = typer.session,
			bodyTyper = typer.bodyTyper,
			b = bodyTyper.activeBuilder,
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
			return typeMapComprehensionId(typer, keyName, valueName, call, predicate, key, value, span, keySpan,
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
			itemType:Null<CompilerType> = null;
		LoopFlow.enterExpressions(session, scope, predicate == null ? [key, value] : [predicate, key, value], span,
			valueName == null ? [keyName] : [
				keyName,
				valueName
			]);
		if (valueName != null) {
			var entriesId = keyValueComprehensionId(typer, keyName, keySpan, valueName,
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
		var expected = mapExpectation(typer, expectedType),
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
			return structuralComprehensionId(typer, typedIterableId, keyBinding.local, typedConditionId,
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

	static function structuralComprehensionId(typer:ExpressionTyper, iterableId:TypedExprId, item:TypedLocal,
			conditionId:TypedExprId, appendStmt:TypedStmtId, resultName:TypedLocal, initialId:TypedExprId,
			resultId:TypedExprId, span:SourceSpan):TypedExprId {
		var session = typer.session,
			b = typer.bodyTyper.activeBuilder,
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

	@:noReturn
	static function fail(code:DiagnosticCode, message:String, span:SourceSpan):Void
		throw new CompileError(new Diagnostic(code, message, span));
}
