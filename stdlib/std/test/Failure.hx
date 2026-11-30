package std.test;

/** An expectation that did not hold, and where it was asked; or what a test threw, which has no place of its own. */
struct Failure {
	/** What did not hold, with the values involved. */
	public final message:String;

	/** Where the expectation was written; null for a throw. */
	public final location:Null<SourceLocation>;

	/** A failure of `message` at `location`. */
	public function new(message:String, location:Null<SourceLocation>) {
		this.message = message;
		this.location = location;
	}
}
