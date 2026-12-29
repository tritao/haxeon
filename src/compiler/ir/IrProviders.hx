package compiler.ir;

import compiler.core.Provides;
import compiler.core.Provides.ProviderOperation;
import compiler.ir.Ir;
import compiler.ir.IrFunction.IrFunctionKind;

/**
 * The table of generated helpers: which function serves which operation on which type. A generator states it when it creates the
 * function (its `IrFunction.kind`), so the table is an index over the functions, not a second thing to keep in step with them.
 *
 * The passes that need to know what a generated function is (the scalar call ABI of the HashLink and Wasm backends, the optional-scalar
 * flow, the dispatchers, the typing-time liveness of shared helpers) ask this table through the functions below; none of them
 * recognizes a helper by the prefix of its name any more. Do not add a prefix list: give the generator's operation a place here.
 * A function that serves no type declares what it is by another kind (a lambda, a clone, an adapter, a helper).
 */
class IrProviders {
	/** The operation without the detail words after its first colon. */
	public static function base(operation:String):String {
		var colon = operation.find(":");
		return colon == null ? operation : operation.slice(operation.startIndex(), colon);
	}

	/** Whether `operation`'s base is `base` (`base(operation) == base`), without making the base's text. */
	public static function hasBase(operation:String, base:String):Bool
		return StringTools.startsWith(operation, base)
			&& (operation.byteLength() == base.byteLength()
			|| operation.utf8Bytes().get(base.byteLength()) == ":".code);

	/** The detail words after the operation's base (`ProviderOperations.detailed`), or the empty text for none. */
	public static function detail(operation:String):String {
		var colon = operation.find(":");
		return colon == null ? "" : operation.slice(operation.indexAfter(colon));
	}

	/** Whether a call to `fn` may pass an optional-scalar alias as an argument: `$` functions that do not keep it. */
	public static function passesAliases(fn:IrFunction):Bool
		return switch fn.kind {
			case Provider(subject, operation):
				switch base(operation) {
					case ProviderOperation.Equals: !subject.match(Enum(_));
					case ProviderOperation.Hash: true;
					default: false;
				}
			case SourceLambda, GenericSpecialization(_), DefaultArgumentsEntry: true;
			default: false;
		};

	/**
	 * Whether a function of `kind` is the equality helper of a value type, or a copy of one in the scalar call ABI (by the
	 * declaration the copy carries).
	 */
	public static function isValueEquality(kind:IrFunctionKind):Bool {
		while (true)
			switch kind {
				case Provider(subject, operation):
					return base(operation) == ProviderOperation.Equals && !subject.match(Enum(_));
				case ScalarArguments(_, declaration):
					kind = declaration;
				default:
					return false;
			}
	}

	/** (type key, operation) to function name, for every helper in `functions`. */
	public static function rows(functions:Array<IrFunction>):Map<String, String> {
		var result:Map<String, String> = [];
		for (fn in functions)
			switch fn.provides {
				case Serves(type, operation):
					result.set(row(type, operation), fn.name);
				case None:
			}
		return result;
	}

	/** A newline, not a NUL, between the parts: HashLink compares map keys as C strings, so a NUL would end the key. */
	public static function row(type:IrType, operation:String):String
		return operation + "\n" + TypeKey.of(type).toString();

	/**
	 * `--check-reuse`: every function whose name starts with `$` declares what it is (a kind other than `Ordinary`), and no two functions
	 * serve the same operation on the same type. Returns the first problem found, or null.
	 */
	public static function check(functions:Array<IrFunction>):Null<String> {
		var seen:Map<String, String> = [];
		for (fn in functions)
			switch fn.provides {
				case Serves(type, operation):
					var key = row(type, operation), earlier = seen.get(key);
					if (earlier != null && earlier != fn.name)
						return 'functions "$earlier" and "${fn.name}" both serve "$operation" for "${TypeKey.of(type).toString()}"';
					seen.set(key, fn.name);
				case None:
					if (fn.symbol.hasFlag(IrSymbol.FLAG_SYNTHETIC) && (switch fn.kind {
						case Ordinary: true;
						default: false;
					}))
						return 'function "${fn.name}" is named like a generated helper but does not say what it is';
			}
		return null;
	}
}
