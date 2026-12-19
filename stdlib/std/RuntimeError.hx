package std;

/**
	What a failed runtime check throws on every target (ADR 0033): an index outside an array, a read through null, a cast
	that does not hold. Code branches on `kind`; `message` is the runtime's text, for a report.
**/
class RuntimeError extends Exception {
	/** What the check found. */
	public final kind:RuntimeErrorKind;

	/** A failure of kind `kind`, reported as `message`. */
	public function new(kind:RuntimeErrorKind, message:String) {
		super(message);
		this.kind = kind;
	}

	/**
		Throws the failure of kind `kind` (the kind's index) with `message`, or the kind's own message when it is null. Every
		runtime calls this when a check fails: the Wasm backends from the failing check, HashLink's runtime through the hook it
		registers. The compiler keeps it for a program that has a check that can fail, and for HashLink's `install`.
	**/
	@:noCompletion public static function raise(kind:Int, message:Null<String>):Void {
		var found:RuntimeErrorKind = switch kind {
			case 0: RuntimeErrorKind.IndexOutOfBounds;
			case 1: RuntimeErrorKind.NullAccess;
			case 2: RuntimeErrorKind.InvalidCast;
			case 3: RuntimeErrorKind.InvalidLength;
			default: RuntimeErrorKind.InvalidState;
		};
		throw new RuntimeError(found, message != null ? message : defaultMessage(found));
	}

	/**
		Gives the runtime `raise`: HashLink's entry calls this first, so every failed check, the runtime's own included,
		throws a `RuntimeError`. The Wasm backends call `raise` from each check and leave this out.
	**/
	@:noCompletion public static function install():Void {
		#if !wasm
		installNative(raise);
		#end
	}

	static function defaultMessage(kind:RuntimeErrorKind):String
		return switch kind {
			case IndexOutOfBounds: "Array index out of bounds";
			case NullAccess: "Null access";
			case InvalidCast: "Invalid cast";
			case InvalidLength: "Invalid length";
			case InvalidState: "Invalid runtime state";
		};
}

@:hlNative("haxeon_runtime", "__runtime_error_install")
internal extern function installNative(raise:(Int, Null<String>) -> Void):Void;
