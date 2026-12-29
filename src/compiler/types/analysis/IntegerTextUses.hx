package compiler.types.analysis;

import compiler.core.StdlibNames;
import compiler.types.TypedAst.IntegerTextUse;
import compiler.types.TypedAst.TypedAstTools;
import compiler.types.TypedAst.TypedFunction;
import compiler.types.TypedBody;
import compiler.types.TypedBody.TypedExprId;

/**
 * The uses of String's integer positions and sizes in a typed body (`IntegerTextUse`), which `haxeon lint --only integer-text`
 * reports. A build that keeps a session finds them in each function it types and each body it checks alone, and keeps them with
 * the unit (`LintFact.IntegerText`), so a lint of a warm session reads them without the bodies.
 */
class IntegerTextUses {
	/** Adds the uses in `fn`'s body to `out`, as written in `unit`. */
	public static function inFunction(fn:TypedFunction, unit:String, out:Array<IntegerTextUse>):Void
		TypedAstTools.withBody(fn, body -> inBody(body, unit, out));

	static function inBody(body:TypedBody, unit:String, out:Array<IntegerTextUse>):Void {
		// Most bodies have none, and a walk makes its callbacks: look through the expressions first.
		var any = false;
		for (index in 0...body.exprCount)
			if (operationAt(body, index) != null) {
				any = true;
				break;
			}
		if (!any)
			return;
		body.walk(_ -> {}, id -> {
			var operation = operationAt(body, id);
			if (operation != null) {
				var op:String = operation;
				out.push({span: body.decodeExprSpan(id), operation: op, unit: unit});
			}
		});
	}

	static function operationAt(body:TypedBody, id:TypedExprId):Null<String>
		return switch body.exprKindAt(id) {
			case KStringLength: "length";
			case KStringCharCodeAt: "charCodeAt";
			case KStringCharAt: "charAt";
			case KStringSubstring: "substr/substring";
			case KStringIndexOf: "indexOf";
			case KCall: called(body.strings[body.exprArg0At(id)]);
			default: null;
		};

	/** The operation a call of the function `name` is: the runtime's integer searches, and StringBuf's member (an abstract's). */
	static function called(name:String):Null<String> {
		if (name == "__string_index_of_from" || name == StdlibNames.WASM_STRINGS_INDEX_OF)
			return "indexOf";
		if (name == "__string_last_index_of"
			|| name == "__string_last_index_of_from"
			|| name == StdlibNames.WASM_STRINGS_LAST_INDEX_OF)
			return "lastIndexOf";
		if (name == StdlibNames.WASM_STRINGS_CHAR_AT)
			return "charAt";
		if (name == StdlibNames.WASM_STRINGS_SUBSTRING || name == StdlibNames.WASM_STRINGS_SUBSTRING_TO_END)
			return "substr/substring";
		return name.indexOf("StringBuf.addSub") >= 0 ? "StringBuf.addSub" : null;
	}
}
