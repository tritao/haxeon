package compiler.types.typing;

import compiler.syntax.Ast.AstExpression;
import compiler.types.NativeTypeDescriptor.NativeTypeAnnotationValue;

/**
 * The value of a field default written with literals and operators alone, such as `3 + 4`: one `typeInfo<T>()` records and a
 * wire codec may give an absent field. It computes what the program computes for the same operands. Null for anything else,
 * which the record's constructor or decoder evaluates.
 */
class ConstantDefaults {
	public static function fold(value:AstExpression):Null<NativeTypeAnnotationValue>
		return switch value {
			case IntegerLiteral(number, _) | HexBitsLiteral(number, _): IntValue(number);
			case FloatLiteral(number, _): FloatValue(number);
			case StringLiteral(text, _): StringValue(text);
			case BoolLiteral(flag, _): BoolValue(flag);
			case Negate(inner, _): switch fold(inner) {
					case IntValue(number): IntValue(-number);
					case FloatValue(number): FloatValue(-number);
					case _: null;
				};
			case Not(inner, _): switch fold(inner) {
					case BoolValue(flag): BoolValue(!flag);
					case _: null;
				};
			case And(left, right, _): switch [fold(left), fold(right)] {
					case [BoolValue(a), BoolValue(b)]: BoolValue(a && b);
					case _: null;
				};
			case Or(left, right, _): switch [fold(left), fold(right)] {
					case [BoolValue(a), BoolValue(b)]: BoolValue(a || b);
					case _: null;
				};
			case Add(left, right, _): switch [fold(left), fold(right)] {
					case [StringValue(a), StringValue(b)]: StringValue(a + b);
					case [IntValue(a), IntValue(b)]: IntValue(a + b);
					case [a, b]: number(a, b, (x, y) -> x + y);
				};
			case Sub(left, right, _): switch [fold(left), fold(right)] {
					case [IntValue(a), IntValue(b)]: IntValue(a - b);
					case [a, b]: number(a, b, (x, y) -> x - y);
				};
			case Mul(left, right, _): switch [fold(left), fold(right)] {
					case [IntValue(a), IntValue(b)]: IntValue(a * b);
					case [a, b]: number(a, b, (x, y) -> x * y);
				};
			// Division is of Floats, whatever it divides.
			case Div(left, right, _): number(fold(left), fold(right), (x, y) -> x / y);
			case _: null;
		};

	/** `apply` of two numbers as Floats, when both are numbers and the result is finite. */
	static function number(left:Null<NativeTypeAnnotationValue>, right:Null<NativeTypeAnnotationValue>,
			apply:(Float, Float) -> Float):Null<NativeTypeAnnotationValue> {
		var a = asFloat(left), b = asFloat(right);
		if (a == null || b == null)
			return null;
		var result = apply(a, b);
		return Math.isFinite(result) ? FloatValue(result) : null;
	}

	static function asFloat(value:Null<NativeTypeAnnotationValue>):Null<Float>
		return switch value {
			case IntValue(number): number;
			case FloatValue(number): number;
			case _: null;
		};
}
