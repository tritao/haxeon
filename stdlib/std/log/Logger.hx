package std.log;

import std.time.DateTime;

/**
 * Writes records under a name (`server`, `server.http`) to a sink, those at its level and above. A logger made without a
 * sink or a level follows the process's (`Logger.setDefaultSink`, `Logger.setDefaultLevel`) as they are when it writes, so
 * a logger made before the program configures logging writes as configured.
 */
class Logger {
	static var defaultSink:Null<Sink>;
	static var defaultLevel = Level.Info;
	#if !wasm
	static final defaultLock = new std.thread.Mutex();
	#end

	/** The name records are written under. */
	public final name:String;

	final ownSink:Null<Sink>;
	final ownLevel:Null<Level>;

	/** A logger named `name`, writing to `sink` at `level`, or to the process's sink and level where either is null. */
	public function new(name:String, ?sink:Sink, ?level:Level) {
		this.name = name;
		ownSink = sink;
		ownLevel = level;
	}

	/** The sink loggers made without one write to: from the start, a `TextSink` on the standard error. */
	public static function setDefaultSink(sink:Sink):Void {
		#if !wasm
		defaultLock.acquire();
		defer defaultLock.release();
		#end
		defaultSink = sink;
	}

	/** The level of loggers made without one: from the start, `Info`. */
	public static function setDefaultLevel(level:Level):Void
		defaultLevel = level;

	/** The level this logger writes at and above. */
	public function level():Level
		return ownLevel ?? defaultLevel;

	/** Whether a record at `level` would be written: worth asking before building an expensive message. */
	public function isEnabled(level:Level):Bool
		return Comparison.compare(level, this.level()) >= 0;

	/** A logger named `name` under this one (`server` then `server.http`), with its sink and level. */
	public function child(name:String):Logger
		return new Logger(this.name + "." + name, ownSink, ownLevel);

	/** Writes `message` at `level`, with `fields`, when the level is enabled. */
	public function log(level:Level, message:String, ?fields:Array<Field>):Void {
		if (!isEnabled(level))
			return;
		sink().write(new Record(DateTime.now(), level, name, message, fields ?? []));
	}

	/** Writes `message` at `Debug`. */
	public function debug(message:String, ?fields:Array<Field>):Void
		log(Debug, message, fields);

	/** Writes `message` at `Info`. */
	public function info(message:String, ?fields:Array<Field>):Void
		log(Info, message, fields);

	/** Writes `message` at `Warn`. */
	public function warn(message:String, ?fields:Array<Field>):Void
		log(Warn, message, fields);

	/** Writes `message` at `Error`. */
	public function error(message:String, ?fields:Array<Field>):Void
		log(Error, message, fields);

	function sink():Sink {
		var own = ownSink;
		if (own != null)
			return own;
		var shared = defaultSink;
		if (shared != null)
			return shared;
		#if !wasm
		defaultLock.acquire();
		defer defaultLock.release();
		shared = defaultSink;
		if (shared != null)
			return shared;
		#end
		var created:Sink = new TextSink();
		defaultSink = created;
		return created;
	}
}
