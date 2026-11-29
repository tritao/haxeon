package std.net;

#if wasm
#error "std.net is not available on Wasm: a Wasm module has no sockets until its host offers them"
#end
/**
 * Why opening a connection or a socket failed: what `TcpStream.connect`, `TcpListener.bind`, `UdpSocket.bind` and
 * `Dns.resolve` answer as their `Err`. Once open, a socket fails as every stream does, with a `std.io.IoError`
 * (ADR 0007 section 11).
 */
enum NetError {
	/** The name resolves to no address. */
	NotFound;

	/** Nothing listens at the address: the peer refused the connection. */
	ConnectionRefused;

	/** No route reaches the address: the network or the host is unreachable. */
	Unreachable;

	/** Something already listens at the address. */
	AddressInUse;

	/** The address is not one of this host's, where a bind needs one. */
	AddressNotAvailable;

	/** The system refused: a port below 1024 without the right, or a firewall. */
	PermissionDenied;

	/** The connection was not made within the time given. */
	TimedOut;

	/** This system cannot do it, such as an IPv6 address where IPv6 is off. */
	Unsupported;

	/** Another failure: the system's `code` (`errno`, a resolver code, or `WSAGetLastError` on Windows) and its `message`. */
	Io(code:Int, message:String);

	/** The failure in a few words, for a message: `"connection refused"`, or an `Io`'s own message. */
	public function describe():String
		return switch this {
			case NotFound: "not found";
			case ConnectionRefused: "connection refused";
			case Unreachable: "unreachable";
			case AddressInUse: "address in use";
			case AddressNotAvailable: "address not available";
			case PermissionDenied: "permission denied";
			case TimedOut: "timed out";
			case Unsupported: "not supported";
			case Io(_, message): message;
		}
}
