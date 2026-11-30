package std.log;

/**
 * Where records go. A sink may be shared by loggers on several threads, so `write` takes each record whole. Logging never
 * fails the code that logs: a sink that cannot write a record drops it.
 */
interface Sink {
	/** Writes `record`, or drops it when it cannot. */
	function write(record:Record):Void;
}
