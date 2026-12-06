package compiler.types;

import compiler.core.StdlibNames;
import compiler.syntax.Ast.AstFunction;

/**
 * The instance methods the compiler expands at each call (`Span.get`): declared `extern`, without a body, in a class of the
 * standard library. Every rule about them asks here: a call expands where its method is resolved (`CallResolver`), with or
 * without `this` or `super` written, and since no body exists, such a method has no function value, no subclass replaces
 * it, and it implements no interface's method.
 */
@:nullSafety(Strict)
class IntrinsicMembers {
	/** Each by its qualified name; `StdlibNames` lists them among the intrinsics too. */
	static final MEMBERS:Map<String, Bool> = [StdlibNames.SPAN_GET => true];

	/** Whether `method`, declared as `qualified` (`runtime.memory.Span.get`), is an intrinsic instance method. */
	public static function isMember(qualified:String, method:AstFunction):Bool
		return method.isExtern == true && !method.isStatic && MEMBERS.exists(qualified);
}
