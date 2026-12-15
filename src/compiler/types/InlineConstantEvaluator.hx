package compiler.types;

import compiler.types.Type.CompilerType;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedBody.TypedBodyBuilder;
import compiler.types.TypedBody.TypedExprId;

private enum InlineConstantValue {
	Integer(value:Int);

	/** An `Int64` beyond Int's range, by its high and low 32 bits; no operation folds it. */
	Long(high:Int, low:Int);

	Floating(value:Float);
	Text(value:String);
	Boolean(value:Bool);
	NullValue;

	/** A constructor without arguments: an enum value has no identity, so the constructor is the value. */
	Constructor(enumName:String, index:Int);
}

/** Evaluates the side-effect-free expression subset allowed in inline fields. */
@:nullSafety(Strict)
class InlineConstantEvaluator {
	public static function evaluate(expression:TypedExpression):Null<TypedExpression> {
		var value = evaluateValue(expression);
		if (value == null)
			return null;
		return literal(value, expression.span, expression.type);
	}

	/**
	 * The constant `expression` located at `span`, where it is used, as Haxe locates an inlined constant; `expression` itself when it
	 * does not evaluate. A use then holds no position of the declaration, which a warm build does not retype the use for when only
	 * the declaration's position moves.
	 */
	public static function locatedAt(expression:TypedExpression, span:compiler.core.Source.SourceSpan):TypedExpression {
		var value = evaluateValue(expression);
		return value == null ? expression : literal(value, span, expression.type);
	}

	/** Columnar version of `locatedAt`, emitting directly into `b` with an optional semantic reference. */
	public static function emitLocatedId(b:TypedBodyBuilder, expression:TypedExpression,
			span:compiler.core.Source.SourceSpan, ?semanticReference:String):TypedExprId {
		var value = evaluateValue(expression),
			id = value == null ? b.encodeExpr(expression) : emitLiteralId(b, value, span, expression.type);
		if (semanticReference != null)
			b.attachExprExtra(id, TypedExprId.NONE, null, semanticReference);
		return id;
	}

	/**
	 * The text of `expression` when it is a constant Int or Bool, as the runtime prints it; null otherwise. A sized integer
	 * (unsigned ones print differently), a Float (each target formats its digits its own way) or a nullable value stays a
	 * conversion at runtime.
	 */
	public static function text(expression:TypedExpression):Null<String> {
		if (!expression.type.match(TInt | TBool))
			return null;
		return switch evaluateValue(expression) {
			case InlineConstantValue.Integer(number): Std.string(number);
			case InlineConstantValue.Boolean(flag): flag ? "true" : "false";
			default: null;
		};
	}

	/** Columnar version of `text`. */
	public static function textId(b:TypedBodyBuilder, id:TypedExprId):Null<String> {
		if (!b.exprTypeAt(id).match(TInt | TBool))
			return null;
		return switch evaluateValueId(b, id) {
			case InlineConstantValue.Integer(number): Std.string(number);
			case InlineConstantValue.Boolean(flag): flag ? "true" : "false";
			default: null;
		};
	}

	static function evaluateValueId(b:TypedBodyBuilder, id:TypedExprId):Null<InlineConstantValue> {
		var value = evaluateOperationId(b, id);
		if (value == null || !b.exprTypeAt(id).match(TNativeScalar("f32")))
			return value;
		var rounded = switch value {
			case InlineConstantValue.Floating(number): NativeTypeDescriptor.float32DefaultValue(number);
			case InlineConstantValue.Integer(number): NativeTypeDescriptor.float32DefaultValue(number);
			default: null;
		};
		return rounded == null ? null : InlineConstantValue.Floating(rounded);
	}

	static function evaluateOperationId(b:TypedBodyBuilder, id:TypedExprId):Null<InlineConstantValue> {
		return switch b.exprKindAt(id) {
			case KIntLiteral: InlineConstantValue.Integer(b.exprArg0At(id));
			case KInt64Literal: InlineConstantValue.Long(b.exprArg0At(id), b.exprArg1At(id));
			case KFloatLiteral: InlineConstantValue.Floating(b.floatAt(b.exprArg0At(id)));
			case KStringLiteral: InlineConstantValue.Text(b.stringAt(b.exprArg0At(id)));
			case KBoolLiteral: InlineConstantValue.Boolean(b.exprArg0At(id) != 0);
			case KNullLiteral: InlineConstantValue.NullValue;
			case KEnumLiteral: InlineConstantValue.Constructor(b.stringAt(b.exprArg0At(id)), b.exprArg1At(id));
			case KEnumConstruct if (b.exprAuxAt(id) < 0 || b.poolAt(b.exprAuxAt(id) + 1) == 0):
				InlineConstantValue.Constructor(b.stringAt(b.exprArg0At(id)), b.exprArg1At(id));
			case KIntToFloat:
				switch evaluateValueId(b, b.exprArg0At(id)) {
					case InlineConstantValue.Integer(number): InlineConstantValue.Floating(number);
					case InlineConstantValue.Floating(number): InlineConstantValue.Floating(number);
					default: null;
				}
			case KIntToInt64:
				switch evaluateValueId(b, b.exprArg0At(id)) {
					case InlineConstantValue.Integer(number): InlineConstantValue.Long(number < 0 ? -1 : 0, number);
					case other: other;
				}
			case KFloatToInt:
				switch evaluateValueId(b, b.exprArg0At(id)) {
					case InlineConstantValue.Floating(number): InlineConstantValue.Integer(Std.int(number));
					case InlineConstantValue.Integer(number): InlineConstantValue.Integer(number);
					default: null;
				}
			case KNullableWrap, KCast, KAbiCast, KParameterConversion: evaluateValueId(b, b.exprArg0At(id));
			case KAdd: add(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)));
			case KSub: numericBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 1);
			case KMul: numericBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 2);
			case KDiv: numericBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 3);
			case KMod: numericBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 4);
			case KBitAnd: integerBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 0);
			case KBitXor: integerBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 1);
			case KBitOr: integerBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 2);
			case KShiftLeft:
				integerBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 3);
			case KShiftRight:
				integerBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 4);
			case KUnsignedShiftRight:
				integerBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 5);
			case KNegate: negate(evaluateValueId(b, b.exprArg0At(id)));
			case KLess: compare(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 0);
			case KLessEqual: compare(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 1);
			case KEqual: compare(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), 2);
			case KNot:
				switch evaluateValueId(b, b.exprArg0At(id)) {
					case InlineConstantValue.Boolean(flag): InlineConstantValue.Boolean(!flag);
					default: null;
				}
			case KAnd: booleanBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), true);
			case KOr: booleanBinary(evaluateValueId(b, b.exprArg0At(id)), evaluateValueId(b, b.exprArg1At(id)), false);
			case KConditional:
				switch evaluateValueId(b, b.exprArg0At(id)) {
					case InlineConstantValue.Boolean(flag):
						evaluateValueId(b, flag ? b.exprArg1At(id) : b.exprAuxAt(id));
					default: null;
				}
			default: null;
		};
	}

	static function emitLiteralId(b:TypedBodyBuilder, value:InlineConstantValue, span:compiler.core.Source.SourceSpan,
			type:CompilerType):TypedExprId {
		switch type {
			case TAbstract(_, _, representation):
				return b.emitAbiCastId(emitLiteralId(b, value, span, representation), type, span);
			case TNullable(element):
				var innerId = switch value {
					case NullValue: b.emitNullLiteral(TNull, span);
					default: emitLiteralId(b, value, span, element);
				};
				return b.emitNullableWrapId(innerId, type, span);
			default:
		}
		return switch value {
			case InlineConstantValue.Integer(number):
				b.emitIntLiteral(number, TypeRelations.integerKind(type) != null ? type : TInt, span);
			case InlineConstantValue.Long(high, low):
				b.emitInt64Literal(high, low, type.match(TNativeScalar("u64")) ? type : TInt64, span);
			case InlineConstantValue.Floating(number):
				b.emitFloatLiteral(number, type.match(TNativeScalar("f32")) ? type : TFloat, span);
			case InlineConstantValue.Text(text): b.emitStringLiteral(text, TString, span);
			case InlineConstantValue.Boolean(flag): b.emitBoolLiteral(flag, TBool, span);
			case InlineConstantValue.NullValue: b.emitNullLiteral(TNull, span);
			case InlineConstantValue.Constructor(name, index): b.emitEnumLiteral(name, index, type, span);
		};
	}

	/** The constant `expression` evaluates to; a Float32 one rounded to 32 bits, as it is computed when the program runs. */
	static function evaluateValue(expression:TypedExpression):Null<InlineConstantValue> {
		var value = evaluateOperation(expression);
		if (value == null || !expression.type.match(TNativeScalar("f32")))
			return value;
		var rounded = switch value {
			case InlineConstantValue.Floating(number): NativeTypeDescriptor.float32DefaultValue(number);
			case InlineConstantValue.Integer(number): NativeTypeDescriptor.float32DefaultValue(number);
			default: null;
		};
		return rounded == null ? null : InlineConstantValue.Floating(rounded);
	}

	static function evaluateOperation(expression:TypedExpression):Null<InlineConstantValue> {
		return switch expression.expression {
			case TIntLiteral(number): InlineConstantValue.Integer(number);
			case TInt64Literal(high, low): InlineConstantValue.Long(high, low);
			case TFloatLiteral(number): InlineConstantValue.Floating(number);
			case TStringLiteral(text): InlineConstantValue.Text(text);
			case TBoolLiteral(flag): InlineConstantValue.Boolean(flag);
			case TNullLiteral: InlineConstantValue.NullValue;
			case TEnumLiteral(name, index): InlineConstantValue.Constructor(name, index);
			case TEnumConstruct(name, index,
				arguments) if (arguments.length == 0): InlineConstantValue.Constructor(name, index);
			case TIntToFloat(inner):
				switch evaluateValue(inner) {
					case InlineConstantValue.Integer(number): InlineConstantValue.Floating(number);
					case InlineConstantValue.Floating(number): InlineConstantValue.Floating(number);
					default: null;
				}
			case TIntToInt64(inner):
				switch evaluateValue(inner) {
					case InlineConstantValue.Integer(number): InlineConstantValue.Long(number < 0 ? -1 : 0, number);
					case other: other;
				}
			case TFloatToInt(inner):
				switch evaluateValue(inner) {
					case InlineConstantValue.Floating(number): InlineConstantValue.Integer(Std.int(number));
					case InlineConstantValue.Integer(number): InlineConstantValue.Integer(number);
					default: null;
				}
			case TNullableWrap(inner), TCast(inner), TAbiCast(inner),
				TParameterConversion(inner, _): evaluateValue(inner);
			case TAdd(left, right): add(evaluateValue(left), evaluateValue(right));
			case TSub(left, right): numericBinary(evaluateValue(left), evaluateValue(right), 1);
			case TMul(left, right): numericBinary(evaluateValue(left), evaluateValue(right), 2);
			case TDiv(left, right): numericBinary(evaluateValue(left), evaluateValue(right), 3);
			case TMod(left, right): numericBinary(evaluateValue(left), evaluateValue(right), 4);
			case TBitAnd(left, right): integerBinary(evaluateValue(left), evaluateValue(right), 0);
			case TBitXor(left, right): integerBinary(evaluateValue(left), evaluateValue(right), 1);
			case TBitOr(left, right): integerBinary(evaluateValue(left), evaluateValue(right), 2);
			case TShiftLeft(left, right): integerBinary(evaluateValue(left), evaluateValue(right), 3);
			case TShiftRight(left, right): integerBinary(evaluateValue(left), evaluateValue(right), 4);
			case TUnsignedShiftRight(left, right): integerBinary(evaluateValue(left), evaluateValue(right), 5);
			case TNegate(inner): negate(evaluateValue(inner));
			case TLess(left, right): compare(evaluateValue(left), evaluateValue(right), 0);
			case TLessEqual(left, right): compare(evaluateValue(left), evaluateValue(right), 1);
			case TEqual(left, right): compare(evaluateValue(left), evaluateValue(right), 2);
			case TNot(inner):
				switch evaluateValue(inner) {
					case InlineConstantValue.Boolean(flag): InlineConstantValue.Boolean(!flag);
					default: null;
				}
			case TAnd(left, right): booleanBinary(evaluateValue(left), evaluateValue(right), true);
			case TOr(left, right): booleanBinary(evaluateValue(left), evaluateValue(right), false);
			case TConditional(condition, whenTrue, whenFalse):
				switch evaluateValue(condition) {
					case InlineConstantValue.Boolean(flag): evaluateValue(flag ? whenTrue : whenFalse);
					default: null;
				}
			default: null;
		};
	}

	static function literal(value:InlineConstantValue, span:compiler.core.Source.SourceSpan,
			type:CompilerType):TypedExpression {
		// Folding changes the expression, not its checked type. Rebuild representation boundaries rather than
		// asking assignability to convert a raw literal back into a closed abstract.
		switch type {
			case TAbstract(_, _, representation):
				return new TypedExpression(TAbiCast(literal(value, span, representation)), type, span);
			case TNullable(element):
				var inner = switch value {
					case NullValue: new TypedExpression(TNullLiteral, TNull, span);
					default: literal(value, span, element);
				};
				return new TypedExpression(TNullableWrap(inner), type, span);
			default:
		}
		return switch value {
			// An integer constant keeps its integer type, a sized one included (ADR 0024), as a Float32 one does.
			case InlineConstantValue.Integer(number): new TypedExpression(TIntLiteral(number),
				TypeRelations.integerKind(type) != null ? type : TInt, span);
			case InlineConstantValue.Long(high, low): new TypedExpression(TInt64Literal(high, low),
				type.match(TNativeScalar("u64")) ? type : TInt64, span);
			case InlineConstantValue.Floating(number): new TypedExpression(TFloatLiteral(number),
				type.match(TNativeScalar("f32")) ? type : TFloat, span);
			case InlineConstantValue.Text(text): new TypedExpression(TStringLiteral(text), TString, span);
			case InlineConstantValue.Boolean(flag): new TypedExpression(TBoolLiteral(flag), TBool, span);
			case InlineConstantValue.NullValue: new TypedExpression(TNullLiteral, TNull, span);
			case InlineConstantValue.Constructor(name, index): new TypedExpression(TEnumLiteral(name, index), type,
				span);
		};
	}

	static function add(left:Null<InlineConstantValue>, right:Null<InlineConstantValue>):Null<InlineConstantValue> {
		var leftText = textValue(left), rightText = textValue(right);
		if (leftText != null && rightText != null)
			return InlineConstantValue.Text(leftText + rightText);
		return numericBinary(left, right, 0);
	}

	static function negate(value:Null<InlineConstantValue>):Null<InlineConstantValue>
		return switch value {
			case InlineConstantValue.Integer(number): InlineConstantValue.Integer(-number);
			case InlineConstantValue.Floating(number): InlineConstantValue.Floating(-number);
			default: null;
		};

	static function numericBinary(left:Null<InlineConstantValue>, right:Null<InlineConstantValue>,
			operation:Int):Null<InlineConstantValue> {
		var leftInteger = integerValue(left),
			rightInteger = integerValue(right);
		if (operation != 3 && leftInteger != null && rightInteger != null)
			return switch operation {
				case 0: InlineConstantValue.Integer(leftInteger + rightInteger);
				case 1: InlineConstantValue.Integer(leftInteger - rightInteger);
				case 2: InlineConstantValue.Integer(leftInteger * rightInteger);
				// No divisor of zero folds; one of -1 leaves no remainder, and the host's `-2147483648 % -1` may trap.
				case 4: rightInteger == 0 ? null : InlineConstantValue.Integer(rightInteger == -1 ? 0 : leftInteger
					% rightInteger);
				default: null;
			};
		var leftNumber = numberValue(left), rightNumber = numberValue(right);
		// `/` is IEEE float division, so a zero divisor folds to an infinity or
		// NaN exactly as it evaluates at runtime (Math.POSITIVE_INFINITY relies
		// on this). Float `%` stays unfolded.
		if (leftNumber == null || rightNumber == null || operation == 4)
			return null;
		return switch operation {
			case 0: InlineConstantValue.Floating(leftNumber + rightNumber);
			case 1: InlineConstantValue.Floating(leftNumber - rightNumber);
			case 2: InlineConstantValue.Floating(leftNumber * rightNumber);
			case 3: InlineConstantValue.Floating(leftNumber / rightNumber);
			default: null;
		};
	}

	static function integerBinary(left:Null<InlineConstantValue>, right:Null<InlineConstantValue>,
			operation:Int):Null<InlineConstantValue> {
		var leftLong = longValue(left), rightLong = longValue(right);
		// An Int64 operand makes the operation 64-bit; a shift counts with the right operand's low bits either way.
		if (leftLong != null && rightLong != null && (left.match(Long(_, _)) || right.match(Long(_, _)))) {
			var count = haxe.Int64.toInt(rightLong) & 63;
			var bits = switch operation {
				case 0: haxe.Int64.and(leftLong, rightLong);
				case 1: haxe.Int64.xor(leftLong, rightLong);
				case 2: haxe.Int64.or(leftLong, rightLong);
				case 3: haxe.Int64.shl(leftLong, count);
				case 4: haxe.Int64.shr(leftLong, count);
				case 5: haxe.Int64.ushr(leftLong, count);
				default: return null;
			};
			return InlineConstantValue.Long(bits.high, bits.low);
		}
		var leftInteger = integerValue(left),
			rightInteger = integerValue(right);
		if (leftInteger == null || rightInteger == null)
			return null;
		return switch operation {
			case 0: InlineConstantValue.Integer(leftInteger & rightInteger);
			case 1: InlineConstantValue.Integer(leftInteger ^ rightInteger);
			case 2: InlineConstantValue.Integer(leftInteger | rightInteger);
			// A shift counts with the low 5 bits, as every target does, rather than whatever the host does past 31.
			case 3: InlineConstantValue.Integer(leftInteger << (rightInteger & 31));
			case 4: InlineConstantValue.Integer(leftInteger >> (rightInteger & 31));
			case 5: InlineConstantValue.Integer(leftInteger >>> (rightInteger & 31));
			default: null;
		};
	}

	static function compare(left:Null<InlineConstantValue>, right:Null<InlineConstantValue>,
			operation:Int):Null<InlineConstantValue> {
		var leftNumber = numberValue(left), rightNumber = numberValue(right);
		if (leftNumber != null && rightNumber != null)
			return InlineConstantValue.Boolean(operation == 0 ? leftNumber < rightNumber : operation == 1 ? leftNumber
				<= rightNumber : leftNumber == rightNumber);
		var leftText = textValue(left), rightText = textValue(right);
		if (leftText != null && rightText != null) {
			var order = Reflect.compare(leftText, rightText);
			return InlineConstantValue.Boolean(operation == 0 ? order < 0 : operation == 1 ? order <= 0 : order == 0);
		}
		return switch left {
			case InlineConstantValue.Boolean(leftFlag):
				switch right {
					case InlineConstantValue.Boolean(rightFlag):
						operation == 2 ? InlineConstantValue.Boolean(leftFlag == rightFlag) : null;
					default: null;
				};
			case InlineConstantValue.NullValue:
				switch right {
					case InlineConstantValue.NullValue: operation == 2 ? InlineConstantValue.Boolean(true) : null;
					default: null;
				};
			default: null;
		};
	}

	static function booleanBinary(left:Null<InlineConstantValue>, right:Null<InlineConstantValue>,
			and:Bool):Null<InlineConstantValue>
		return switch left {
			case InlineConstantValue.Boolean(leftFlag):
				switch right {
					case InlineConstantValue.Boolean(rightFlag):
						InlineConstantValue.Boolean(and ? leftFlag && rightFlag : leftFlag || rightFlag);
					default: null;
				};
			default: null;
		};

	/** `value` as 64 bits: an Int one sign-extended. */
	static function longValue(value:Null<InlineConstantValue>):Null<haxe.Int64>
		return switch value {
			case InlineConstantValue.Integer(number): haxe.Int64.ofInt(number);
			case InlineConstantValue.Long(high, low): haxe.Int64.make(high, low);
			default: null;
		};

	static function integerValue(value:Null<InlineConstantValue>):Null<Int>
		return switch value {
			case InlineConstantValue.Integer(number): number;
			default: null;
		};

	static function numberValue(value:Null<InlineConstantValue>):Null<Float>
		return switch value {
			case InlineConstantValue.Integer(number): number;
			case InlineConstantValue.Floating(number): number;
			default: null;
		};

	static function textValue(value:Null<InlineConstantValue>):Null<String>
		return switch value {
			case InlineConstantValue.Text(text): text;
			default: null;
		};
}
