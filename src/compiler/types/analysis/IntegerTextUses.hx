package compiler.types.analysis;

import compiler.types.TypedAst.IntegerTextUse;
import compiler.types.TypedAst.TypedExpression;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedAst.TypedStatement;
import compiler.types.TypedBody;
import compiler.types.TypedChildren;

/**
 * The uses of String's integer positions and sizes in a typed body (`IntegerTextUse`), which `haxeon lint --only integer-text`
 * reports. A build that keeps a session finds them in each function it types and each body it checks alone, and keeps them with
 * the unit (`LintFact.IntegerText`), so a lint of a warm session reads them without the bodies.
 */
@:nullSafety(Strict)
class IntegerTextUses {
	/** Adds the uses in `fn`'s body to `out`, as written in `unit`. */
	public static function inFunction(fn:TypedFunction, unit:String, out:Array<IntegerTextUse>):Void {
		var body = fn.body;
		if (body != null)
			inBody(body, unit, out);
		else
			inStatements(fn.statements, unit, out);
	}

	static function inBody(body:TypedBody, unit:String, out:Array<IntegerTextUse>):Void
		body.walk(_ -> {}, id -> {
			var operation = switch body.exprKindAt(id) {
				case KStringLength: "length";
				case KStringCharCodeAt: "charCodeAt";
				case KStringCharAt: "charAt";
				case KStringSubstring: "substr/substring";
				case KStringIndexOf: "indexOf";
				case KCall: called(body.strings[body.exprArg0At(id)]);
				default: null;
			};
			if (operation != null) {
				var op:String = operation;
				out.push({span: body.decodeExprSpan(id), operation: op, unit: unit});
			}
		});

	static function inStatements(items:Array<TypedStatement>, unit:String, out:Array<IntegerTextUse>):Void
		for (item in items)
			TypedChildren.ofStatement(item, value -> inExpression(value, unit, out),
				nested -> inStatements(nested, unit, out));

	static function inExpression(value:TypedExpression, unit:String, out:Array<IntegerTextUse>):Void {
		var operation = switch value.expression {
			case TStringLength(_): "length";
			case TStringCharCodeAt(_, _): "charCodeAt";
			case TStringCharAt(_, _): "charAt";
			case TStringSubstring(_, _, _): "substr/substring";
			case TStringIndexOf(_, _): "indexOf";
			case TCall(name, _): called(name);
			default: null;
		}
		if (operation != null) {
			var op:String = operation;
			out.push({span: value.span, operation: op, unit: unit});
		}
		TypedChildren.ofExpression(value.expression, child -> inExpression(child, unit, out),
			nested -> inStatements(nested, unit, out));
	}

	/** The operation a call of the function `name` is: the runtime's integer searches, and StringBuf's member (an abstract's). */
	static function called(name:String):Null<String> {
		if (name == "__string_index_of_from")
			return "indexOf";
		if (name == "__string_last_index_of" || name == "__string_last_index_of_from")
			return "lastIndexOf";
		return name.indexOf("StringBuf.addSub") >= 0 ? "StringBuf.addSub" : null;
	}
}
