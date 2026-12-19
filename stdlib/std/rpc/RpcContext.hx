package std.rpc;

import std.async.Future;
import std.bytes.Bytes;

/**
 * What a handler answers a request through: `respond` or `fail`, once. A request can be cancelled or expire while the
 * handler works, which then answers nothing; neither undoes what the handler did.
 */
class RpcContext<Response> {
	final state:RpcRequestState;
	final encode:Response->Bytes;
	final complete:(Bytes, Null<RpcError>) -> Bool;

	internal function new(state:RpcRequestState, @:escaping encode:Response->Bytes,
			@:escaping complete:(Bytes, Null<RpcError>) -> Bool) {
		this.state = state;
		this.encode = encode;
		this.complete = complete;
	}

	/** When the request expires, on the connection's `TimeSource`. */
	public function deadline():std.time.Instant
		return state.deadline;

	/** Whether the request was cancelled or has expired, so an answer would be dropped. */
	public function isCancelled():Bool
		return state.isCancelled();

	/** Answers the request with `value`: false when it was already answered, cancelled or expired. */
	public function respond(value:Response):Bool {
		if (!state.isActive())
			return false;
		return complete(encode(value), null);
	}

	@:noWarning("catch-dynamic", "throw-non-exception")
	function respondFuture(future:Future<Response>):Void {
		@:privateAccess state.onCancel = () -> future.cancel();
		future.onComplete(outcome -> {
			if (!state.isActive())
				return;
			// An answer the service expects to give is in its response type; a bug in its producer throws there.
			try {
				switch outcome {
					case Success(value): respond(value);
					case Cancelled: fail(HandlerCancelled);
					case Stopped: fail(HandlerStopped);
				}
			} catch (error:Exception) {
				if (!state.isActive())
					throw error;
				fail(HandlerFailed);
			}
		});
	}

	/** Answers the request with the failure `error`: false when it was already answered, cancelled or expired. */
	public function fail(error:RpcError):Bool {
		if (!state.isActive())
			return false;
		return complete(Bytes.alloc(0), error);
	}
}
