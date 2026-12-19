package haxe.io;

/**
 * What an input or output throws for a `haxe.io.Error`: the exception carries the error, and a catch of `haxe.io.Error`
 * sees the error itself (`unwrap`), so code written for Haxe, where the error is thrown as it is, catches it unchanged.
 */
class IoException extends Exception {
	/** What went wrong. */
	public final error:Error;

	/** The exception for `error`, whose message names it. */
	public function new(error:Error) {
		super(Std.string(error));
		this.error = error;
	}

	/** The error, which a catch of `haxe.io.Error` binds. */
	override public function unwrap():Dynamic
		return error;
}
