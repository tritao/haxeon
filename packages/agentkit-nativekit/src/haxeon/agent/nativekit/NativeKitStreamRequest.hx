package haxeon.agent.nativekit;

import haxeon.agent.Cancelable;
import haxeon.agent.HttpStreamSink;
import haxeon.platform.event.EventPump;
import haxeon.platform.http.HttpExchange;

/** One in-flight streaming request, reaching its sink's terminal state exactly once. */
internal class NativeKitStreamRequest implements Cancelable {
	var exchange:Null<HttpExchange>;
	var sink:Null<HttpStreamSink>;
	var finished:Bool;

	/** The request `exchange` streams to `sink`; with no exchange, one that has already failed or been deferred. */
	public function new(exchange:Null<HttpExchange>, sink:HttpStreamSink) {
		this.exchange = exchange;
		this.sink = sink;
		finished = exchange == null;
		if (exchange == null) {
			this.sink = null;
			return;
		}
		exchange.response.onComplete(outcome -> switch outcome {
			case Success(Ok(response)):
				var current = this.sink;
				if (!finished && current != null)
					current.headers(response.statusCode);
			case _:
		});
		exchange.onData(bytes -> {
			var current = this.sink;
			if (!finished && current != null)
				current.chunk(bytes);
		});
		exchange.complete.onComplete(outcome -> {
			if (finished)
				return;
			finished = true;
			var current = this.sink;
			this.exchange = null;
			this.sink = null;
			if (current == null)
				return;
			switch outcome {
				case Success(Ok(_)): current.complete();
				case Success(Err(error)): current.fail("Network error: " + error.describe());
				case Cancelled: current.fail("The HTTP request was cancelled");
				case Stopped: current.fail("The HTTP request was abandoned");
			}
		});
	}

	/** Delivers `message` asynchronously on `events` so `postStream` never calls `sink.fail` re-entrantly. */
	public static function deferredFailure(events:EventPump, sink:HttpStreamSink,
			message:String):NativeKitStreamRequest {
		var request = new NativeKitStreamRequest(null, sink);
		request.finished = false;
		request.sink = sink;
		events.post(() -> {
			if (request.finished)
				return;
			request.finished = true;
			var current = request.sink;
			request.sink = null;
			if (current != null)
				current.fail(message);
		});
		return request;
	}

	public function cancel():Void {
		if (finished)
			return;
		finished = true;
		var current = exchange;
		exchange = null;
		sink = null;
		if (current != null)
			current.cancel();
	}
}
