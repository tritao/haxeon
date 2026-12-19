package compiler.types.typing.calls;

import compiler.syntax.AstBody.AstExprKind;
import compiler.syntax.AstExprList;
import compiler.core.Diagnostic;
import compiler.core.Diagnostic.CompileError;
import compiler.core.DiagnosticCode;
import compiler.core.Source.SourceSpan;
import compiler.syntax.Ast.AstArgument;
import compiler.syntax.Ast.AstExpression;
import compiler.syntax.Ast.AstType;
import compiler.core.StdlibNames;

/**
 * Haxe's rest parameters (`function f(...values:Int)`): a last parameter of type `haxe.Rest<T>` receives the arguments from its
 * position on, which the call passes packed in an array (`f(1, 2, 3)` passes `[1, 2, 3]`, `f()` an empty one), or an array of
 * them as it is (`f(...array)`), which `haxe.Rest` holds. A function's value is called with the `haxe.Rest` itself.
 */
class RestArguments {
	/** Whether `type` is a rest parameter's, `haxe.Rest<T>`. */
	public static function isRest(type:AstType):Bool
		return switch type {
			case AppliedType(name, [_]) if (name == StdlibNames.REST || name == "haxe.Rest"): true;
			default: false;
		};

	/**
	 * The arguments of a call to a function with `parameters`, after `leading` arguments typed already: those a rest parameter
	 * receives packed into one, or its spread array as it is. Unchanged when the last parameter is not a rest parameter.
	 */
	public static function pack(parameters:Array<AstArgument>, arguments:AstExprList, leading:Int,
			span:SourceSpan):AstExprList {
		if (parameters.length == 0 || !isRest(parameters[parameters.length - 1].type)) {
			rejectSpread(arguments);
			return arguments;
		}
		return packAt(parameters.length - 1 - leading, arguments, span);
	}

	/** Whether a function type's argument is a rest parameter's, `haxe.Rest<T>`: a function value is called as its function is. */
	public static function isRestValue(type:compiler.types.Type.CompilerType):Bool
		return switch type {
			case TAbstract(declaration, [_], _) if (declaration.name == StdlibNames.REST): true;
			default: false;
		};

	/** The arguments with those from `restIndex` on packed for the rest parameter there, or its spread array as it is. */
	public static function packAt(restIndex:Int, arguments:AstExprList, span:SourceSpan):AstExprList {
		if (restIndex < 0 || arguments.length < restIndex) {
			rejectSpread(arguments);
			return arguments;
		}
		var written = arguments.toSyntax(), fixed = written.slice(0, restIndex), rest = written.slice(restIndex);
		rejectSpread(arguments.slice(0, restIndex));
		if (rest.length == 1)
			switch rest[0] {
				case Spread(array, _):
					fixed.push(array);
					return AstExprList.ofSyntax(fixed);
				default:
			}
		rejectSpread(arguments.slice(restIndex));
		var restSpan = rest.length == 0 ? span : arguments.span(restIndex).merge(arguments.span(arguments.length - 1));
		fixed.push(ArrayLiteral(rest, restSpan));
		return AstExprList.ofSyntax(fixed);
	}

	/** A spread passes a rest argument only, alone and last. */
	public static function rejectSpread(arguments:AstExprList):Void
		for (index in 0...arguments.length)
			if (arguments.kind(index) == KSpread)
				throw new CompileError(new Diagnostic(DiagnosticCode.CALL_FORM,
					"A spread `...values` passes a rest argument, as a call's last argument", arguments.span(index)));
}
