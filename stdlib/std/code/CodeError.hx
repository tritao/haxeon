package std.code;

/**
 * Why loading a module, applying a patch or retiring modules failed. Each case carries the runtime's message. A call with a
 * function id the module does not have, or on a disposed module, is a bug and throws instead.
 */
enum CodeError {
	/** The bytes are not a module or patch this runtime reads. */
	BadFormat(message:String);

	/** The patch was made for another revision than the one the module runs. */
	StalePatch(message:String);

	/** The patch changes what a running module cannot take, the layout of a type its objects have say. */
	Incompatible(message:String);

	/** The runtime could not compile the patched functions. */
	JitFailed(message:String);

	/**
	 * The patch applied, but initializers of the fields it added threw on existing objects, which hold zero values in those
	 * fields: the module runs the new revision.
	 */
	MigrationFailed(message:String);

	/** Nothing applied: closures the program stored still reach a function the patch drops; the message says which. */
	ClosuresHeld(message:String);

	/** Modules wait to retire while something still holds them; the message says what. */
	RetirementBlocked(message:String);

	/** The failure for a message: the runtime's own words. */
	public function describe():String
		return switch this {
			case BadFormat(message) | StalePatch(message) | Incompatible(message) | JitFailed(message)
				| MigrationFailed(message)
				| ClosuresHeld(message) | RetirementBlocked(message):
				message;
		}
}
