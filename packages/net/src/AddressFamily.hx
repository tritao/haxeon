package haxeon.net;

/** Which addresses of a name `Dns.resolve` answers. */
enum AddressFamily {
	/** Both kinds, in the order the system prefers. */
	Any;

	/** IPv4 addresses only. */
	IPv4;

	/** IPv6 addresses only. */
	IPv6;
}
