package haxeon.net;

import haxeon.platform.NativeKitError;
import haxeon.platform.NativeKitStatus;
import haxeon.platform.event.EventPump;
import haxeon.platform.interop.DisposalRegistration;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitIoTypes.NativeIoStreamInfo;
import nativekit.ffi.NativeKitTypes.EventKind;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import std.async.Future;
import std.async.Outcome;
import std.async.Promise;
import std.bytes.Bytes;

/**
 * What a `TcpSocket` and an `IpcPipe` have in common: a connection that carries bytes both ways.
 *
 * Handlers run in `EventPump.poll`, and are set on the thread that polls. Received bytes come to `onData`, or are taken
 * with `read` when `onReadable` tells of them. Unread ones stay with NativeKit, which stops reading the socket at its
 * high-water mark, so a program that reads slowly (or called `pause`) slows its peer instead of filling memory. `write`,
 * `shutdown` and `read` work from any thread.
 *
 * A connection read with `onData` releases itself after `onClose`. Any other, and one to be given up early, is released
 * with `dispose`; the runtime's shutdown does it for those left. Using a connection that is over is no mistake, as it can
 * end at any time: it answers `Err(Network(Closed))`.
 */
abstract class StreamSocket implements Disposable {
	/** Whether the connection is over, or was disposed. */
	public private(set) var closed = false;

	final events:EventPump;
	final key:Int;
	final registration:DisposalRegistration;
	var connectHandler:Null<(Result<Void, NativeKitError>) -> Void> = null;
	var dataHandler:Null<(Bytes) -> Void> = null;
	var readableHandler:Null<() -> Void> = null;
	var drainHandler:Null<() -> Void> = null;
	var endHandler:Null<() -> Void> = null;
	var closeHandler:Null<(Null<NativeKitError>) -> Void> = null;
	var paused = false;
	/** Everything the peer sent was read. */
	var ended = false;
	/** Whether `onClose` was told, and what. */
	var closeTold = false;
	var failure:Null<NativeKitError> = null;
	var released = false;

	internal function new(events:EventPump, key:Int) {
		this.events = events;
		this.key = key;
		registration = events.registerShutdown(dispose);
		IoRouter.attach(events, key, receive);
	}

	/**
	 * Gives each piece of what the peer sends to `handler`, in order, starting with what already arrived. The pieces are as
	 * they came: a message may be split over several, or share one with the next.
	 */
	public function onData(escaping handler:(Bytes) -> Void):Void {
		dataHandler = handler;
		drain();
	}

	/**
	 * Registers `handler` for bytes to `read`, in place of `onData`. It runs again only after `read` answered null, so read
	 * until then.
	 */
	public function onReadable(escaping handler:() -> Void):Void
		readableHandler = handler;

	/** Registers `handler` to run when writing is possible again after it answered `Err(Busy)`. */
	public function onWriteDrain(escaping handler:() -> Void):Void
		drainHandler = handler;

	/**
	 * Registers `handler` for the end of what the peer sends, after `onData` got all of it. This side can go on writing; the
	 * connection is over once it calls `shutdown` too, or `dispose`.
	 */
	public function onEnd(escaping handler:() -> Void):Void {
		endHandler = handler;
		if (ended)
			handler();
	}

	/**
	 * Registers `handler` for the end of the connection, after `onData` got what came before: with null when both sides
	 * finished, else with what broke it. `dispose` does not call it.
	 */
	public function onClose(escaping handler:(Null<NativeKitError>) -> Void):Void {
		closeHandler = handler;
		if (closeTold)
			handler(failure);
	}

	/** Stops giving bytes to `onData`, until `resume`. */
	public function pause():Void
		paused = true;

	/** Goes on after `pause`, starting with what arrived meanwhile. */
	public function resume():Void {
		if (!paused)
			return;
		paused = false;
		drain();
		tellClosed();
	}

	/**
	 * Takes up to `maxBytes` (1 or more) of what arrived. Null says that nothing is there yet, and no bytes that the peer
	 * sends no more.
	 */
	public function read(maxBytes:Int = 65536):Result<Null<Bytes>, NativeKitError> {
		var buffer = Bytes.alloc(maxBytes.max(1));
		var count = try readInto(buffer);
		if (count == null)
			return Ok(null);
		return Ok(count == buffer.length ? buffer : buffer.sub(0, count));
	}

	/**
	 * Sends `bytes`, all or none of them: `Err(Busy)` says that none were taken, because too many wait for the peer to read
	 * them. Go on at `onWriteDrain`. `Ok` says that they were taken, not that they arrived.
	 */
	public function write(bytes:Bytes):Result<Void, NativeKitError>
		return answer(writeNative(bytes), "write");

	/** Sends `text` in UTF-8, as `write` does. */
	public function writeText(text:String):Result<Void, NativeKitError>
		return write(Bytes.ofString(text));

	/** Ends this side of the connection, after what was written. The peer can go on sending. */
	public function shutdown():Result<Void, NativeKitError>
		return answer(shutdownNative(), "shutdown");

	/** How many bytes arrived and were not read yet. */
	public function bufferedBytes():Int64 {
		var info = infoNative();
		return info == null ? 0 : info.get_buffered_bytes();
	}

	/** How many written bytes were not sent yet. */
	public function pendingBytes():Int64 {
		var info = infoNative();
		return info == null ? 0 : info.get_pending_bytes();
	}

	/** Ends the connection at once, dropping what was not sent. No handler runs any more. Repeated calls are safe. */
	public function dispose():Void {
		var waiting = connectHandler;
		connectHandler = null;
		release();
		if (waiting != null)
			waiting(Err(Cancelled));
	}

	/** Reads into `buffer`: how many bytes, 0 for the end, or null for nothing yet. */
	internal abstract function readInto(buffer:Bytes):Result<Null<Int>, NativeKitError>;

	internal abstract function writeNative(bytes:Bytes):NativeResult;

	internal abstract function shutdownNative():NativeResult;

	/** The connection's counters, or null once it is released. */
	internal abstract function infoNative():Null<NativeIoStreamInfo>;

	internal abstract function closeNative():Void;

	/** Runs when the connection was made, before anything of it reaches the program. */
	internal function connected():Void {}

	/** The future of `socket`, which is connecting: cancelling it gives the connection up. */
	internal static function connecting<T:StreamSocket>(socket:T):Future<Result<T, NativeKitError>> {
		var promise = Promise<Result<T, NativeKitError>>();
		promise.setControls(socket.dispose);
		socket.connectHandler = result -> {
			// Nobody would release a connection whose future is no longer observed.
			if (promise.future.isComplete()) {
				socket.dispose();
				return;
			}
			promise.resolve(switch result {
				case Ok(): Success(Ok(socket));
				case Err(Cancelled): Outcome.Cancelled;
				case Err(error): Success(Err(error));
			});
		};
		return promise.future;
	}

	/** What a native read answered, as `readInto` does. */
	internal static function readResult(status:NativeResult, count:Int64):Result<Null<Int>, NativeKitError>
		return switch status {
			case NativeResult.Ok: Ok(count.toInt());
			case NativeResult.IoWouldBlock: Ok(null);
			case NativeResult.ErrorInvalidHandle: Err(Network(Closed));
			case _: Err(NativeKitStatus.reported(status, NativeKit.nk_last_error()));
		};

	/** The handle ends with `dispose`, maybe on another thread: that too is a closed connection. */
	internal static function answer(status:NativeResult, operation:String):Result<Void, NativeKitError>
		return status == NativeResult.ErrorInvalidHandle ? Err(Network(Closed))
			: NativeKitStatus.result(status, operation, NativeKit.nk_last_error());

	function receive(kind:EventKind, result:NativeResult):() -> Void
		return switch kind {
			case EventKind.IoData: arrived;
			case EventKind.IoWriteDrain: () -> if (!released && drainHandler != null) drainHandler();
			case EventKind.IoConnected: () -> settleConnect(Ok());
			case EventKind.IoClosed: () -> finish(result);
			case _: IoRouter.settled;
		};

	function arrived():Void {
		if (dataHandler != null)
			drain();
		else if (!released && readableHandler != null)
			readableHandler();
	}

	function settleConnect(result:Result<Void, NativeKitError>):Void {
		var waiting = connectHandler;
		connectHandler = null;
		if (released)
			return;
		if (result.isOk())
			connected();
		if (waiting != null)
			waiting(result);
	}

	function finish(result:NativeResult):Void {
		if (released)
			return;
		closed = true;
		var error = result == NativeResult.Ok ? null : NativeKitStatus.reported(result, "");
		failure = error;
		if (connectHandler != null) {
			settleConnect(Err(error ?? Network(Closed)));
			release();
			return;
		}
		drain();
		tellClosed();
	}

	/** Tells `onClose`, unless the program is to get bytes before it. */
	function tellClosed():Void {
		if (!closed || closeTold || released || (paused && dataHandler != null))
			return;
		closeTold = true;
		// Reading with `read` can go on; with `onData` nothing is left.
		if (dataHandler != null) {
			var handler = closeHandler;
			release();
			if (handler != null)
				handler(failure);
		} else if (closeHandler != null)
			closeHandler(failure);
	}

	/** Reads what arrived and gives it to `onData`. */
	function drain():Void {
		while (!paused && !ended && !released) {
			final handler = dataHandler;
			if (handler == null)
				return;
			var count = switch readInto(IoRouter.scratch) {
				case Ok(read): read;
				// The connection broke: its closing event says why.
				case Err(_): return;
			};
			if (count == null)
				return;
			ended = count == 0;
			try {
				if (!ended)
					handler(IoRouter.scratch.sub(0, count));
				else if (endHandler != null)
					endHandler();
			} catch (error:Exception) {
				// NativeKit announces nothing before the rest was read.
				events.post(arrived);
				throw error;
			}
		}
	}

	function release():Void {
		if (released)
			return;
		released = true;
		closed = true;
		IoRouter.detach(key);
		registration.detach();
		dataHandler = null;
		readableHandler = null;
		drainHandler = null;
		endHandler = null;
		closeHandler = null;
		closeNative();
	}
}
