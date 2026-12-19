package std.rpc;

import std.time.Instant;
import std.time.TimeSource;

/**
 * The client side of an RPC peer: connects through its connector, handshakes, and reconnects with backoff when the
 * connection drops. It does nothing by itself: `poll` does the work, and `nextWakeAt` says when to poll next, for a host to
 * arm its own timer. Each connection attempt has a new generation; no call or resource-creating request is replayed on a
 * new connection.
 */
class RpcClient {
	/** Where the client is in connecting. */
	public var state(default, null):RpcClientState = Disconnected;

	/**
	 * The number of the current connection attempt, which each new attempt advances: what `isCurrent` compares a token
	 * with.
	 */
	public var generation(default, null):Int = 0;

	/** Why the last connection failed or dropped, or null. */
	public var lastError(default, null):Null<RpcError>;

	/** The application name the peer gave in the handshake, once connected. */
	public var remoteApplication(default, null):Null<String>;

	/** Whether reconnecting is paused while offline until `retryNow` resumes it. */
	public var paused(default, null):Bool = false;

	final connector:RpcConnector;
	final time:TimeSource;
	final random:Void->Float;
	final options:RpcPeerOptions;
	final ready:(RpcConnection, Int, Array<String>) -> Void;
	final baseBackoffMs:Int;
	final maxBackoffMs:Int;
	final connectTimeoutMs:Int;
	var ceiling:Array<String>;
	var retryStep:Float;
	var retryAt:Instant;
	var connectDeadline:Instant;
	var connectedAt:Instant;
	var attempt:Null<RpcConnectAttempt>;
	var handshake:Null<RpcHandshake>;
	var connection:Null<RpcConnection>;
	var activeTransport:Null<MessageTransport>;
	var polling:Bool = false;

	/**
	 * A client connecting through `connector`, reading the time from `time` and with `random` giving a value in [0,
	 * 1) for the backoff's jitter. `ready` is called with each new connection, its generation and the capabilities
	 * agreed. Retries wait from `baseBackoffMs`, doubling up to `maxBackoffMs`; an attempt gives up after
	 * `connectTimeoutMs`.
	 */
	public function new(connector:RpcConnector, time:TimeSource, @:escaping random:Void->Float, options:RpcPeerOptions,
			@:escaping ready:(RpcConnection, Int, Array<String>) -> Void, baseBackoffMs:Int = 100,
			maxBackoffMs:Int = 10000,
			connectTimeoutMs:Int = 10000) {
		if (baseBackoffMs < 1 || maxBackoffMs < baseBackoffMs || connectTimeoutMs < 1)
			throw new Exception("Invalid RPC reconnect limits");
		this.connector = connector;
		this.time = time;
		this.random = random;
		this.options = options;
		this.ready = ready;
		this.baseBackoffMs = baseBackoffMs;
		this.maxBackoffMs = maxBackoffMs;
		this.connectTimeoutMs = connectTimeoutMs;
		ceiling = options.offered();
		retryStep = baseBackoffMs;
		var now = time.now();
		retryAt = now;
		connectDeadline = now;
		connectedAt = now;
	}

	/** The open connection, or null when the client is not connected. */
	public function current():Null<RpcConnection>
		return state == Connected && connection != null && connection.isOpen() ? connection : null;

	/** The capabilities the handshake agreed on, while connected; empty otherwise. */
	public function capabilities():Array<String>
		return state == Connected ? ceiling.copy() : [];

	/** Fence application work deferred from the explicit ready/resume hook. */
	public function isCurrent(token:Int):Bool
		return token == generation && current() != null;

	/**
	 * When `poll` next has work, on `time`: the next retry, the attempt's or handshake's deadline, or the
	 * connection's next request deadline. Null when there is none.
	 */
	public function nextWakeAt():Null<Instant> {
		return switch state {
			case Disconnected: paused ? null : retryAt;
			case Connecting: connectDeadline;
			case Handshaking: handshake == null ? null : handshake.deadline;
			case Connected: connection == null ? null : connection.nextDeadline();
			case Closed: null;
		};
	}

	/**
		Suspends reconnecting while offline: drops any live connection, handshake, or pending dial and keeps `poll` from
		redialing until `retryNow` resumes it. A closed client stays closed.
	**/
	public function pause():Void {
		if (state == Closed)
			return;
		paused = true;
		var wasActive = state != Disconnected;
		state = Disconnected;
		if (wasActive)
			lastError = Disconnected(false);
		var pending = attempt;
		attempt = null;
		var negotiating = handshake;
		handshake = null;
		var established = connection;
		connection = null;
		var transport = activeTransport;
		activeTransport = null;
		if (pending != null)
			pending.cancel();
		if (negotiating != null)
			negotiating.close();
		if (established != null)
			established.close();
		else if (negotiating == null && transport != null)
			transport.close();
	}

	/**
		Retries now instead of waiting out the backoff, for a host that learned the network is back or changed. A client that is
		waiting to retry (Disconnected) or paused dials at the next poll with the backoff reset. With `redial`, a client that is
		connecting, handshaking or connected is dropped first, because its socket belongs to the old network and is dead; without
		it only a client that is waiting is touched, so a healthy connection survives. A closed client stays closed (its error was
		terminal).
	**/
	public function retryNow(redial:Bool = false):Void {
		if (state == Closed)
			return;
		paused = false;
		if (state != Disconnected) {
			if (!redial)
				return;
			failed(NetworkChanged);
			if (state == Closed)
				return;
		}
		retryStep = baseBackoffMs;
		retryAt = time.now();
	}

	/** Closes the client for good: abandons an attempt, closes the connection, and never connects again. */
	public function close():Void {
		if (state == Closed)
			return;
		paused = false;
		state = Closed;
		var pending = attempt;
		attempt = null;
		var negotiating = handshake;
		handshake = null;
		var established = connection;
		connection = null;
		var transport = activeTransport;
		activeTransport = null;
		if (pending != null)
			pending.cancel();
		if (negotiating != null)
			negotiating.close();
		if (established != null)
			established.close();
		else if (negotiating == null && transport != null)
			transport.close();
	}

	/**
	 * Whether connecting again may succeed after `error`: a dropped or slow connection, as the connector says for its own
	 * failure. A refusal, a protocol or capability mismatch and a broken protocol are terminal.
	 */
	static function retryable(error:RpcError):Bool
		return switch error {
			case ConnectFailed(_, again): again;
			case Disconnected(_), TimedOut(_), Busy, ConnectTimeout, HandshakeTimeout, NetworkChanged: true;
			default: false;
		}

	@:noWarning("catch-dynamic", "throw-non-exception")
	function failed(error:RpcError):Void {
		lastError = error;
		if (!retryable(error)) {
			close();
			return;
		}
		var sample:Float;
		try
			sample = random()
		catch (failure:Exception) {
			close();
			throw failure;
		}
		if (!Math.isFinite(sample) || sample < 0 || sample > 1) {
			close();
			throw new Exception("RPC random source must return a value in [0,1]");
		}
		state = Disconnected;
		var pending = attempt;
		attempt = null;
		var negotiating = handshake;
		handshake = null;
		var established = connection;
		connection = null;
		var transport = activeTransport;
		activeTransport = null;
		if (pending != null)
			pending.cancel();
		if (negotiating != null)
			negotiating.close();
		retryAt = time.now().after(retryStep * (0.5 + 0.5 * sample) / 1000);
		retryStep = Math.min(maxBackoffMs, retryStep * 2);
		if (established != null)
			established.close();
		else if (negotiating == null && transport != null)
			transport.close();
	}

	@:noWarning("catch-dynamic", "throw-non-exception")
	function start():Void {
		if (generation == 0x7fffffff) {
			failed(GenerationExhausted);
			return;
		}
		generation++;
		var token = generation;
		state = Connecting;
		connectDeadline = time.now().after(connectTimeoutMs / 1000);
		var pending:RpcConnectAttempt;
		try
			pending = connector.connect(result -> {
				if (generation != token || state != Connecting || !time.now().isBefore(connectDeadline)) {
					switch result {
						case Ok(transport):
							if (transport != activeTransport)
								transport.close();
						case Err(_):
					}
					return;
				}
				attempt = null;
				switch result {
					case Ok(transport):
						if (!transport.isOpen()) {
							failed(Disconnected(false));
							return;
						}
						activeTransport = transport;
						handshake = RpcHandshake.client(transport, time, options, ceiling);
						state = Handshaking;
					case Err(error):
						failed(error);
				}
			})
				catch (error:Exception) {
			if (generation != token || state != Connecting)
				throw error;
			failed(ConnectFailed("the connector threw", true));
			return;
		}
		if (generation == token && state == Connecting)
			attempt = pending;
		else
			pending.cancel();
	}

	/**
	 * Does the client's pending work: connects or retries when it is time, handshakes, and handles up to
	 * `messageBudget` messages and `byteBudget` bytes of the connection. Throws when called from inside itself.
	 */
	public function poll(messageBudget:Int = 32, ?byteBudget:Int):Void {
		var bytes = byteBudget == null ? options.maxMessageBytes : byteBudget;
		if (messageBudget < 1 || bytes < options.maxMessageBytes)
			throw new Exception("Invalid RPC client poll budget");
		if (polling)
			throw new Exception("RPC client poll is not reentrant");
		polling = true;
		defer polling = false;
		pollInternal(messageBudget, bytes);
	}

	function pollInternal(messageBudget:Int, byteBudget:Int):Void {
		switch state {
			case Disconnected:
				if (!paused && !time.now().isBefore(retryAt))
					start();
			case Connecting:
				if (!time.now().isBefore(connectDeadline))
					failed(ConnectTimeout);
			case Handshaking:
				var negotiating = handshake;
				if (negotiating == null)
					throw new Exception("Missing RPC handshake");
				negotiating.poll();
				if (negotiating.isFinished()) {
					var established = negotiating.connection;
					if (established == null) {
						failed(negotiating.failure ?? Disconnected(false));
					} else {
						handshake = null;
						connection = established;
						ceiling = negotiating.capabilities();
						remoteApplication = negotiating.remoteApplication;
						state = Connected;
						connectedAt = time.now();
						lastError = null;
						ready(established, generation, ceiling.copy());
					}
				}
			case Connected:
				var established = connection;
				if (established == null)
					throw new Exception("Missing RPC connection");
				if (established.isOpen())
					established.poll(messageBudget, byteBudget);
				if (state != Connected || connection != established)
					return;
				if (!established.isOpen()) {
					if (time.now().secondsSince(connectedAt) * 1000 >= maxBackoffMs)
						retryStep = baseBackoffMs;
					failed(established.closeError ?? Disconnected(false));
				}
			case Closed:
		}
	}
}
