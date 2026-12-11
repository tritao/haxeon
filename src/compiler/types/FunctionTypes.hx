package compiler.types;

import compiler.types.Type.CompilerType;

/**
 * The argument lists of a `TFunction`: its argument flags, which may be shorter than its arguments (a missing flag is
 * `NONE`), and its `Void` arguments, which take none.
 *
 * A flag is a set of bits. `OPTIONAL` marks an argument a call may omit. `ESCAPING` marks a function-typed argument the
 * function may keep past the call (`@:escaping`, ADR 0015); without it, the function only calls that argument or passes it
 * to another argument that does not escape either. `SCOPED` marks a span argument the function only borrows for the call
 * (`@:scoped`, ADR 0029 decision 8): a caller may pass a span whose memory lives only as long as the call.
 */
class FunctionTypes {
	public static inline final NONE = 0;
	public static inline final OPTIONAL = 1;
	public static inline final ESCAPING = 2;
	public static inline final SCOPED = 4;

	/**
	 * Whether a function type has an argument of type `Void`, which takes none (`VoidArguments`): `T->U` at `T` = `Void` is the
	 * function with no arguments, so function types compare and unify by their other arguments (`withoutUnits`).
	 */
	public static function hasUnit(arguments:Array<CompilerType>):Bool {
		for (argument in arguments)
			if (Monomorphs.follow(argument).match(TVoid))
				return true;
		return false;
	}

	/** `arguments` without their `Void` ones, and `flags` in step; both as given when there are none. */
	public static function withoutUnits(arguments:Array<CompilerType>,
			flags:Array<Int>):{
				arguments:Array<CompilerType>,
				flags:Array<Int>
			} {
		if (!hasUnit(arguments))
			return {arguments: arguments, flags: flags};
		var kept:Array<CompilerType> = [], keptFlags:Array<Int> = [];
		for (index in 0...arguments.length)
			if (!Monomorphs.follow(arguments[index]).match(TVoid)) {
				kept.push(arguments[index]);
				keptFlags.push(flag(flags, index));
			}
		return {arguments: kept, flags: keptFlags};
	}

	/**
	 * `flags` with `ESCAPING` only on the arguments it means something on, those of function type, so function types compare by
	 * what their marks say: a package whose parameters escape by default (`AstArgument.escapesByDefault`) marks each argument, and
	 * `(Int) -> Void` must stay one type in every package. A type parameter or an unresolved type is no function here, as for
	 * `ClosureEscapes.isBorrowedParameter`.
	 */
	public static function escapingOnFunctions(arguments:Array<CompilerType>, flags:Array<Int>):Array<Int> {
		var cleared:Null<Array<Int>> = null;
		for (index in 0...flags.length)
			if ((flags[index] & ESCAPING) != 0
				&& (index >= arguments.length || !Monomorphs.follow(arguments[index]).match(TFunction(_, _, _)))) {
				if (cleared == null)
					cleared = flags.copy();
				cleared[index] &= ~ESCAPING;
			}
		return cleared == null ? flags : canonical(cleared);
	}

	@:processWide("the flags of every function type without any: a type's flags are copied before they change")
	static final EMPTY_FLAGS:Array<Int> = [];

	/** The flags of a function declared with `arguments`. */
	public static function ofArguments(arguments:Array<compiler.syntax.Ast.AstArgument>):Array<Int> {
		var last = arguments.length - 1;
		while (last >= 0 && ofArgument(arguments[last]) == NONE)
			last--;
		if (last < 0)
			return EMPTY_FLAGS;
		return [for (index in 0...last + 1) ofArgument(arguments[index])];
	}

	/** The flag of one declared argument. */
	public static function ofArgument(argument:compiler.syntax.Ast.AstArgument):Int
		return (compiler.syntax.AstPredicates.isOptionalArgument(argument) ? OPTIONAL : NONE)
			| (compiler.syntax.AstPredicates.isEscapingArgument(argument) ? ESCAPING : NONE)
			| (compiler.syntax.AstPredicates.isScopedArgument(argument) ? SCOPED : NONE);

	/** The flag of argument `index`. */
	public static inline function flag(flags:Array<Int>, index:Int):Int
		return index < flags.length ? flags[index] : NONE;

	/** Whether argument `index` may be omitted. */
	public static function isOptional(flags:Array<Int>, index:Int):Bool
		return (flag(flags, index) & OPTIONAL) != 0;

	/** Whether argument `index` is declared `@:escaping`. */
	public static function isEscaping(flags:Array<Int>, index:Int):Bool
		return (flag(flags, index) & ESCAPING) != 0;

	/** Whether argument `index` is declared `@:scoped`: a span the function borrows only for the call. */
	public static function isScoped(flags:Array<Int>, index:Int):Bool
		return (flag(flags, index) & SCOPED) != 0;

	/** The flags in their shortest form, without trailing `NONE` flags, so equal flags have equal arrays. */
	public static function canonical(flags:Array<Int>):Array<Int> {
		var length = flags.length;
		while (length > 0 && flags[length - 1] == NONE)
			length--;
		if (length == 0)
			return EMPTY_FLAGS;
		return length == flags.length ? flags : flags.slice(0, length);
	}

	public static function sameFlags(left:Array<Int>, right:Array<Int>):Bool {
		var length = left.length > right.length ? left.length : right.length;
		for (index in 0...length)
			if (flag(left, index) != flag(right, index))
				return false;
		return true;
	}

	/**
	 * Whether a value of a function type with flags `actual` can stand for one with `expected`. A required argument cannot stand
	 * for one a call may omit (Haxe's `Cant_force_optional`), and a function that keeps an argument cannot stand for one whose
	 * callers may pass a closure that does not outlive the call, or a span that lives only as long as the call (`SCOPED`).
	 */
	public static function accepts(actual:Array<Int>, expected:Array<Int>):Bool {
		var length = actual.length > expected.length ? actual.length : expected.length;
		for (index in 0...length) {
			if (isOptional(expected, index) && !isOptional(actual, index))
				return false;
			if (isEscaping(actual, index) && !isEscaping(expected, index))
				return false;
			if (isScoped(expected, index) && !isScoped(actual, index))
				return false;
		}
		return true;
	}

	/** How many leading arguments a call must pass: those up to the last required one. */
	public static function requiredCount(flags:Array<Int>, argumentCount:Int):Int {
		var required = argumentCount;
		while (required > 0 && isOptional(flags, required - 1))
			required--;
		return required;
	}
}
