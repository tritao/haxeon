package std.log;

import std.time.DateTime;

/** One thing a logger was told: what it was told, at which level, by which logger and when, with its fields. */
struct Record {
	/** When the logger was told, in UTC. */
	public final time:DateTime;

	/** How much the record matters. */
	public final level:Level;

	/** The name of the logger that wrote it. */
	public final logger:String;

	/** What the logger was told. */
	public final message:String;

	/** The named values beside the message, in the order given. */
	public final fields:Array<Field>;

	/** A record of `message` at `level`, written by `logger` at `time`, with `fields`. */
	public function new(time:DateTime, level:Level, logger:String, message:String, fields:Array<Field>) {
		this.time = time;
		this.level = level;
		this.logger = logger;
		this.message = message;
		this.fields = fields;
	}
}
