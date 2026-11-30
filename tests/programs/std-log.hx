// std.log: loggers by name over a sink, a level threshold, fields beside the message, and the text a TextSink writes.
import std.log.Field;
import std.log.Level;
import std.log.Logger;
import std.log.MemorySink;
import std.log.Record;
import std.log.TextSink;
import std.time.DateTime;

function main():Int {
	var sink = new MemorySink(), server = new Logger("server", sink, Info);
	server.debug("not written: below the level");
	server.info("listening", [new Field("port", "8080")]);
	server.child("http").warn("slow request", [new Field("path", "/a b"), new Field("ms", "1200")]);
	var records = sink.records();
	if (records.length != 2)
		return 1;
	if (records[0].level != Info || records[0].logger != "server" || records[0].message != "listening"
		|| records[0].fields[0].key != "port" || records[0].fields[0].value != "8080")
		return 2;
	if (records[1].level != Warn || records[1].logger != "server.http" || records[1].fields.length != 2)
		return 3;
	if (server.isEnabled(Debug) || !server.isEnabled(Error))
		return 4;

	// A logger made without a sink or level follows the process's, as they are when it writes.
	var later = new Logger("later"), shared = new MemorySink();
	Logger.setDefaultSink(shared);
	Logger.setDefaultLevel(Debug);
	later.debug("written: the default level is now Debug");
	if (shared.records().length != 1 || later.level() != Debug)
		return 5;
	Logger.setDefaultLevel(Info);

	var time = DateTime.of(2026, 11, 30, 12, 0, 0).unwrap();
	var line = TextSink.line(new Record(time, Warn, "server.http", "slow request", [
		new Field("path", "/a b"),
		new Field("ms", "1200"),
		new Field("note", ""),
		new Field("quote", "say \"hi\"\n")
	]));
	if (line
		!= '2026-11-30T12:00:00Z WARN server.http: slow request path="/a b" ms=1200 note="" quote="say \\"hi\\"\\n"')
		return 6;
	sink.clear();
	if (sink.records().length != 0)
		return 7;
	return 42;
}
