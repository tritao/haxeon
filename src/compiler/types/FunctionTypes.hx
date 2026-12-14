package compiler.types;

import compiler.syntax.ArgumentFlags;
import compiler.types.Type.CompilerType;

/**
 * The argument lists of a `TFunction` as types: its `Void` arguments, which take none, and its flags (`ArgumentFlags`) as they
 * compare once the arguments' types are known.
 */
@:nullSafety(Strict)
class FunctionTypes {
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
				keptFlags.push(ArgumentFlags.flag(flags, index));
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
			if ((flags[index] & ArgumentFlags.ESCAPING) != 0
				&& (index >= arguments.length || !Monomorphs.follow(arguments[index]).match(TFunction(_, _, _)))) {
				if (cleared == null)
					cleared = flags.copy();
				cleared[index] &= ~ArgumentFlags.ESCAPING;
			}
		return cleared == null ? flags : ArgumentFlags.canonical(cleared);
	}
}
