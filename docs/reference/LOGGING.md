# Logging

`std.log` writes what a program is doing as records: a message at a level, under a logger's name, with named fields
beside it. A logger hands each record it lets through to a sink, which writes it: as a line of text on the standard error,
unless the program chooses another.

```haxe
import std.log.Field;
import std.log.Logger;

final log = new Logger("server");

function main():Int {
	log.info("listening", [new Field("port", "8080")]);
	log.debug("not written: the level is Info unless the program sets another");
	return 0;
}
```

The standard error then holds a line such as
`2026-11-30T12:00:00.250Z INFO server: listening port=8080`.

## Levels

`Level` orders records by how much they matter, least first: `Debug`, `Info`, `Warn`, `Error`. A logger writes the
records at its level and above.

| Call | What it does |
| --- | --- |
| `new Logger(name)` | a logger following the process's sink and level, as they are when it writes |
| `new Logger(name, sink, level)` | a logger with a sink and level of its own |
| `logger.debug(message, fields)`, `info`, `warn`, `error` | writes `message` at that level, with optional `fields` |
| `logger.log(level, message, fields)` | writes `message` at `level` |
| `logger.isEnabled(level)` | whether a record at `level` would be written: ask before building an expensive message |
| `logger.child(name)` | a logger named `parent.name`, with the parent's sink and level |
| `Logger.setDefaultSink(sink)`, `Logger.setDefaultLevel(level)` | the process's sink and level, `TextSink` on the standard error and `Info` from the start |

A logger made without a sink or level reads the process's when it writes, so one made at a module's top, before `main`
configures logging, writes as configured.

## Sinks

A sink implements `Sink.write(record)`. Logging never fails the code that logs: a sink that cannot write a record drops
it. Sinks are shared by loggers on any thread and take each record whole.

- `TextSink` writes a record as one line: its time as `DateTime.toIso` writes it, its level, its logger's name, its
  message and its fields as `key=value`, the value quoted (with `\"`, `\\`, `\n`, `\r` and `\t` escaped) when it is
  empty or holds a space, a quote, an `=`, a backslash or a control character. `TextSink.line(record)` answers that line.
  It writes to the standard error unless given another `std.io.Writer`.
- `MemorySink` keeps the records (`records()`, `clear()`), for a test to read what was logged.

```haxe
import std.log.Logger;
import std.log.MemorySink;

function main():Int {
	var sink = new MemorySink();
	new Logger("test", sink, Debug).warn("disk almost full");
	return sink.records()[0].message == "disk almost full" ? 0 : 1;
}
```

A `Record` holds `time` (a `std.time.DateTime`), `level`, `logger`, `message` and `fields`, each field a `Field` with a
`key` and a `value`. A field's value is text: interpolation makes one of any value, `new Field("bytes", '$count')`.
