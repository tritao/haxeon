package std;

import std.StackTrace;
import std.ValueException;

/**
	The base of what code throws (docs/design/ERROR_MODEL.md): a misuse throws an `Exception`, and an expected failure is a
	`Result` instead. Haxe's `haxe.Exception` is this type.

	As on Haxe's HashLink target, `throw` throws a value as it is, and a catch clause wraps or unwraps it: a catch of
	`Exception` or a subclass tests `caught(thrown)`, a catch of any other type tests `caughtValue(thrown)`, and
	`catch (e:Dynamic)` binds the thrown value itself (the compiler's `TypedCatchSubject`).
**/
class Exception {
	/** What went wrong, as the exception was made with. */
	public private(set) var message:String;

	/**
	 * The call stack where the exception was made, innermost frame first; for one made for a thrown value, where that
	 * was thrown. Named when first read.
	 */
	public var stackTrace(get, never):StackTrace;

	#if compat_haxe
	/**
	 * The Haxe 4 compatibility call stack where the exception was made, innermost frame first; for one made for a thrown
	 * value, where that was thrown. Named when first read. Prefer `stackTrace` in new Haxeon code.
	 */
	public var stack(get, never):haxe.CallStack;
	#end

	/** The exception this one was thrown for, in a chain: what was caught when this was made, or null. */
	public private(set) var previous:Null<Exception>;

	/** The value that was thrown: the exception itself, unless it wraps another thrown value. */
	public private(set) var native:Dynamic;

	/** The thrown exception, or a `ValueException` wrapping a thrown value that is no exception. */
	@:noCompletion static function caught(value:Dynamic):Exception {
		if (value is Exception)
			return (value:Exception);
		return ValueException(value, null, value);
	}

	/** The value a catch of a type outside `Exception` tests: `caught(value).unwrap()`, without wrapping a value first. */
	@:noCompletion static function caughtValue(value:Dynamic):Dynamic {
		if (value is Exception)
			return (value:Exception).unwrap();
		return value;
	}

	/**
		The frames taken when this exception was made, until `stack` names them: the frames calling the constructor, or for an
		exception made for a value already thrown (`caught`), the frames of that throw (`fromThrow`).
	**/
	final stackFrames:StackTrace.StackFrames;

	final fromThrow:Bool;

	/** `stackTrace` once read: null until then. */
	var namedStackTrace:Null<StackTrace>;

	#if compat_haxe
	/** `stack` once read: null until then. */
	var namedStack:Null<haxe.CallStack>;
	#end

	/** Takes the call stack and initializes fields; purity is inferred from `StackTrace`'s pure stack-capture natives. */
	public function new(message:String, ?previous:Exception, ?native:Dynamic) {
		this.message = message;
		this.previous = previous;
		fromThrow = native != null;
		stackFrames = StackTrace.takeFrames(fromThrow);
		this.native = native == null ? this : native;
	}

	/** Names the frames on the first read and keeps the trace: every read sees the same trace, so reading it changes nothing. */
	@:pure function get_stackTrace():StackTrace {
		var named = namedStackTrace;
		if (named != null)
			return named;
		var trace = fromThrow ? StackTrace.thrownStack(stackFrames) : StackTrace.constructorStack(stackFrames);
		namedStackTrace = trace;
		return trace;
	}

	#if compat_haxe
	/** Names the frames on the first read and keeps the stack: every read sees the same stack, so reading it changes nothing. */
	@:pure function get_stack():haxe.CallStack {
		var named = namedStack;
		if (named != null)
			return named;
		var stack = fromThrow ? haxe.CallStack.thrownStack(stackFrames) : haxe.CallStack.constructorStack(stackFrames);
		namedStack = stack;
		return stack;
	}
	#end

	/**
	 * The value a catch of a type other than `Exception` sees: the exception itself, or the value a
	 * `ValueException` wraps.
	 */
	public function unwrap():Dynamic
		return native;

	/** The message. */
	public function toString():String
		return message;

	/**
		`Exception: <message>` and the stack, as Haxe prints it; with a chain of `previous` exceptions, each from the first
		thrown on, its stack less the frames it shares with the one before it, joined by `Next`.
	**/
	public function details():String {
		if (previous == null)
			return 'Exception: ${toString()}${StackTrace.format(stackTrace)}';
		var result = "",
			current:Null<Exception> = this,
			after:Null<Exception> = null;
		while (current != null) {
			if (after == null)
				result = 'Exception: ${current.message}${StackTrace.format(current.stackTrace)}' + result;
			else
				result =
					'Exception: ${current.message}${StackTrace.format(current.stackTrace.subtract(after.stackTrace))}\n\nNext '
					+ result;
			after = current;
			current = current.previous;
		}
		return result;
	}
}
