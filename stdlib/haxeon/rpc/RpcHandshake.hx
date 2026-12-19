package haxeon.rpc;

import haxe.io.Bytes;
import std.time.Instant;
import std.time.TimeSource;

/**
 * One bounded, nonblocking handshake over a transport: `client` offers capabilities, `server` answers with the ones
 * both sides take. An `RpcClient` runs its own; a server, or a client over a transport of its own, starts one and polls
 * it until `isFinished()`, then takes `connection`, or reads `failure`. Rejection waits for peer close or deadline
 * after sending Refused, so accepted bytes are not discarded by abrupt close.
 */
class RpcHandshake {
	/** The established connection, once the handshake has succeeded; it then owns the transport. */
	public var connection(default, null):Null<RpcConnection>;

	/** Why the handshake failed, once it has. */
	public var failure(default, null):Null<RpcError>;

	/** The peer's application version string, once its Hello or Welcome has arrived. */
	public var remoteApplication(default, null):Null<String>;

	/** When the handshake times out with `HandshakeTimeout`, `options.timeoutMs` after it started. */
	public final deadline:Instant;

	final transport:MessageTransport;
	final time:TimeSource;
	final options:RpcPeerOptions;
	final initiator:Bool;
	final offered:Array<String>;
	final authorize:Null<(String, Array<String>) -> Result<Void, RpcError>>;
	var negotiated:Array<String> = [];
	var outgoing:Null<Bytes>;
	var helloSent:Bool = false;
	var accepted:Bool = false;
	var refusalSent:Bool = false;
	var done:Bool = false;

	private function new(transport:MessageTransport, time:TimeSource, options:RpcPeerOptions, initiator:Bool,
			offered:Array<String>,
			@:escaping authorize:Null<(String, Array<String>) -> Result<Void, RpcError>>) {
		this.transport = transport;
		this.time = time;
		this.options = options;
		this.initiator = initiator;
		this.offered = offered.copy();
		this.authorize = authorize;
		deadline = time.now().after(options.timeoutMs / 1000);
		if (initiator)
			outgoing = RpcProtocol.encode(Hello(RpcProtocol.VERSION, RpcProtocol.CODEC_VERSION, options.application,
				offered),
				options.maxMessageBytes);
	}

	/** Starts the client side over `transport`, offering `offered`, which must be within `options`' offered
	 * capabilities. */
	public static function client(transport:MessageTransport, time:TimeSource, options:RpcPeerOptions,
			offered:Array<String>):RpcHandshake {
		for (capability in offered)
			if (options.offered().indexOf(capability) < 0)
				throw new Exception("Handshake cannot widen policy");
		return new RpcHandshake(transport, time, options, true, offered, null);
	}

	/** Authorization authenticates application-level policy: `authorize` takes the peer's application and the agreed
	 * capabilities, and refuses with an error (usually `AuthorizationFailed(reason)`). Transport authentication must be
	 * completed by the adapter before this handshake is constructed. */
	public static function server(transport:MessageTransport, time:TimeSource, options:RpcPeerOptions,
			@:escaping ?authorize:(String, Array<String>) -> Result<Void, RpcError>):RpcHandshake {
		return new RpcHandshake(transport, time, options, false, options.offered(), authorize);
	}

	/** Whether the handshake has ended: with `connection` when it succeeded, `failure` when it did not. */
	public function isFinished():Bool
		return done;

	/** The capabilities both sides agreed on. */
	public function capabilities():Array<String>
		return negotiated.copy();

	/** Ends the handshake and closes its transport, or the connection when it has one. */
	public function close():Void {
		outgoing = null;
		done = true;
		if (connection != null)
			connection.close();
		else
			transport.close();
	}

	function fail(error:RpcError):Void {
		failure = error;
		close();
	}

	function reject(error:RpcError):Void {
		failure = error;
		outgoing = RpcProtocol.encode(Refused(RpcProtocol.errorToWire(error)), options.maxMessageBytes);
	}

	/** Fails the handshake with `error`: the client closes, and the server refuses the client with it. */
	function refuse(error:RpcError):Void {
		if (initiator)
			fail(error);
		else
			reject(error);
	}

	function negotiate(protocol:Int, codec:Int, application:String, capabilities:Array<String>):Bool {
		if (protocol != RpcProtocol.VERSION || codec != RpcProtocol.CODEC_VERSION) {
			refuse(HandshakeFailed(protocol != RpcProtocol.VERSION ? "unsupported_protocol" : "unsupported_codec"));
			return false;
		}
		remoteApplication = application;
		if (initiator) {
			for (capability in capabilities)
				if (offered.indexOf(capability) < 0) {
					fail(HandshakeFailed("capability_widening"));
					return false;
				}
			negotiated = capabilities.copy();
		} else {
			negotiated = [
				for (capability in offered) if (capabilities.indexOf(capability) >= 0) capability
			];
		}
		for (capability in options.requirements())
			if (negotiated.indexOf(capability) < 0) {
				refuse(MissingCapability(capability));
				return false;
			}
		return true;
	}

	function establish():Void {
		connection = new RpcConnection(transport, time, options.maxMessageBytes, options.maxCalls,
			options.maxQueuedBytes);
		done = true;
	}

	/** Does at most one send and one receive without blocking; call it until `isFinished()`, also on transport
	 * readiness. */
	public function poll():Void {
		if (done)
			return;
		if (!transport.isOpen()) {
			if (failure == null)
				failure = Disconnected(false);
			close();
			return;
		}
		if (!time.now().isBefore(deadline)) {
			if (failure == null)
				failure = HandshakeTimeout;
			close();
			return;
		}
		var bytes = outgoing;
		if (bytes != null) {
			if (!transport.send(bytes))
				return;
			outgoing = null;
			if (initiator)
				helloSent = true;
			else if (accepted) {
				establish();
				return;
			} else {
				refusalSent = true;
				return;
			}
		}
		if (refusalSent)
			return;
		bytes = transport.receive();
		if (bytes == null)
			return;
		var message = switch RpcProtocol.decode(bytes, options.maxMessageBytes) {
			case Ok(message): message;
			case Err(_):
				fail(HandshakeFailed("invalid_handshake"));
				return;
		};
		switch message {
			case Welcome(protocol, codec, application, capabilities) if (initiator && helloSent):
				if (negotiate(protocol, codec, application, capabilities))
					establish();
			case Refused(error) if (initiator && helloSent):
				failure = RpcProtocol.errorFromWire(error);
				close();
			case Hello(protocol, codec, application, capabilities) if (!initiator):
				if (!negotiate(protocol, codec, application, capabilities))
					return;
				var policy = authorize;
				if (policy != null) {
					var decision:Result<Void, RpcError>;
					try
						decision = policy(application, negotiated.copy())
					catch (_:Exception) {
						reject(AuthorizationFailed("the authorization policy failed"));
						return;
					}
					switch decision {
						case Ok():
						case Err(refusal):
							reject(refusal);
							return;
					}
				}
				accepted = true;
				outgoing = RpcProtocol.encode(Welcome(RpcProtocol.VERSION, RpcProtocol.CODEC_VERSION,
					options.application, negotiated),
					options.maxMessageBytes);
			default:
				fail(HandshakeFailed("invalid_handshake"));
		}
	}
}
