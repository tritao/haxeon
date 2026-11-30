package std.log;

import std.io.Stdio;
import std.io.Writer;
import std.text.StringBuilder;
import std.thread.Mutex;

/**
 * Records as lines of text on a stream, the standard error unless another is given, one line each:
 * `2026-11-30T12:00:00.250Z INFO server: listening port=8080 host="local host"`, the time as `DateTime.toIso` writes it.
 * A field's value is quoted when it is empty or holds a space, a quote, an `=`, a backslash or a control character, with
 * `\"`, `\\`, `\n`, `\r` and `\t` escaped.
 */
class TextSink implements Sink {
	final output:Writer;
	final lock = new Mutex();

	/** A sink writing to `output`, the standard error when it is null. */
	public function new(?output:Writer) {
		this.output = output ?? Stdio.stderr();
	}

	/** Writes `record` as one line, ending in a newline; a failed write drops it. */
	public function write(record:Record):Void {
		var text = line(record) + "\n";
		lock.acquire();
		_ = output.writeText(text);
		lock.release();
	}

	/** The line `record` is written as, without its newline. */
	public static function line(record:Record):String {
		var text = new StringBuilder();
		text.append(record.time.toIso());
		text.append(" ");
		text.append(levelName(record.level));
		text.append(" ");
		text.append(record.logger);
		text.append(": ");
		text.append(record.message);
		for (field in record.fields) {
			text.append(" ");
			text.append(field.key);
			text.append("=");
			text.append(quoted(field.value));
		}
		return text.toString();
	}

	/** The name a level is written as. */
	public static function levelName(level:Level):String
		return switch level {
			case Debug: "DEBUG";
			case Info: "INFO";
			case Warn: "WARN";
			case Error: "ERROR";
		};

	static function quoted(value:String):String {
		var plain = value.length > 0;
		for (index in 0...value.length) {
			var code = value.charCodeAt(index);
			if (code <= " ".code || code == "\"".code || code == "=".code || code == "\\".code || code == 127)
				plain = false;
		}
		if (plain)
			return value;
		var text = new StringBuilder();
		text.append("\"");
		for (index in 0...value.length) {
			var code:Int = value.charCodeAt(index);
			switch code {
				case "\"".code: text.append("\\\"");
				case "\\".code: text.append("\\\\");
				case "\n".code: text.append("\\n");
				case "\r".code: text.append("\\r");
				case "\t".code: text.append("\\t");
				default: text.appendChar(code);
			}
		}
		text.append("\"");
		return text.toString();
	}
}
