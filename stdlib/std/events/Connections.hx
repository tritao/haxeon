package std.events;

/**
 * Disposable collection of event `Connection`s that detaches every stored subscription together.
 *
 * Use with `scoped var connections = new Connections();` or `defer connections.dispose();` to manage multiple event
 * listeners with a single cleanup handle.
 */
class Connections implements Disposable {
	final items:Array<Connection> = [];

	/** Number of connections currently tracked in this bag. */
	public var length(get, never):Int;

	/** Creates an empty connection bag. */
	public function new() {}

	inline function get_length():Int
		return items.length;

	/** Adds `connection` to this bag and returns it for chaining. */
	public function add(connection:Connection):Connection {
		if (connection == null)
			throw new Exception("connection must not be null");
		items.push(connection);
		return connection;
	}

	/** Disconnects every stored connection and empties this bag. Idempotent. */
	public function clear():Void {
		if (items.length == 0)
			return;
		final snapshot = items.copy();
		items.truncate(0);
		for (connection in snapshot)
			connection.disconnect();
	}

	/** Alias for `clear`, for `Disposable` cleanup (`scoped var` / `defer`). */
	public function dispose():Void
		clear();
}
