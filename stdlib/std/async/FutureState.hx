package std.async;

/**
 * What a future is whatever it settles with: something that an async function waits for, and in turn one that waits.
 *
 * The body of an async function knows its own future as this (`AsyncTask`), so the public members other than `cancel` are for the
 * code that the compiler makes of one. A program has no use for them.
 */
abstract class FutureState {
	/** Where the body of an async function goes on. */
	public var state:Int = 0;

	/** Whether the body of an async function was cancelled, and ends at its next step. */
	public var cancelled:Bool = false;

	/** Whether the producer was asked to cancel what it does. */
	internal var cancellationRequested:Bool = false;

	/** Whether anything waits for the outcome or has taken it, so that a failure needs no report. */
	internal var observed:Bool = false;

	/** Whether the body has to wait for `future`: it returns at once then, and goes on when that has settled. */
	public function waitsFor(future:FutureState):Bool return false;

	/** Has `cleanup` run when the block of the body that it was registered in ends. */
	public function defers(escaping cleanup:() -> Void):Void {}

	/** How many cleanups are registered: what `unwind` takes to run those registered from here on. */
	public function depth():Int return 0;

	/**
	 * Runs the cleanups registered since `depth` answered `kept`, the last one first, and throws the first exception of theirs,
	 * unless `suppress`: another one is on its way.
	 */
	public function unwind(kept:Int, suppress:Bool):Void {}

	/** Goes on with the async function this is the future of, now that what it waited for has settled. */
	internal function resume():Void {}

	/** Has `task` resumed once this settles, and answers true; or answers false when it has. */
	internal abstract function attach(task:FutureState):Bool;

	/** Requests cancellation. False means no request was made. */
	public abstract function cancel():Bool;
}
