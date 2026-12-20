// @lint:off unused-imports: codec reader/writer/wire helpers are preloaded for compiler-generated Json.encode/decode
package std.json;

import std.json.JsonCodecReader;
import std.json.JsonCodecWriter;
import std.json.JsonReader;
import std.text.StringBuilder;
import std.wire.MessagePackWriter;
import std.wire.WireError;
import std.wire.WireFailure;

/*
 * JSON text read into `JsonValue`s and written from them, called as `Json.parse(text)` after `import std.json.Json;`.
 * `JsonReader` reads it a token at a time instead; typed records are `std.wire.JsonWire`'s.
 */

/**
 * The value `text` holds: one JSON value, with white space around it and nothing else, refusing arrays and objects
 * nested more than `maxDepth` deep. The `Err` says where the text stops being JSON.
 */
function parse(text:String, maxDepth:Int = 512):Result<JsonValue, JsonError> {
	var reader = JsonReader(text, maxDepth);
	var value = JsonTree.read(reader);
	return switch reader.next() {
		case End if (value != null): Ok(value);
		case Failed(error): Err(error);
		case token: throw Exception('the JSON reader read $token after a value');
	}
}

/**
 * `value` as JSON text: compact, or with each array item and object field on a line of its own, indented by `indent`
 * per level. A `Number` is written so it reads back as one (`1.0`, not `1`). Throws for a number that is not finite,
 * which JSON cannot write.
 */
function print(value:JsonValue, indent:String = ""):String {
	var writer = JsonWriter(indent);
	writer.write(value);
	return writer.toString();
}

/** Encodes a value as plain JSON. Haxeon generates the codec for the value's concrete type. */
extern function encode<T>(value:T):String;

/** Decodes one plain JSON value, or gives why the source is not one. Haxeon generates the codec from the expected result type. */
extern function decode<T>(text:String):Result<T, WireError>;

/** Reads values with a stack of open arrays and objects instead of calls, so their depth needs no call stack. */
private class JsonTree {
	/** The value the reader's next tokens hold, or null when the reader failed. */
	public static function read(reader:JsonReader):Null<JsonValue> {
		var open:Array<OpenContainer> = [];
		while (true) {
			var token = reader.next();
			var value:JsonValue;
			switch token {
				case Null:
					value = JsonValue.Null;
				case Bool(scalar):
					value = JsonValue.Bool(scalar);
				case Integer(scalar):
					value = JsonValue.Integer(scalar);
				case Number(scalar):
					value = JsonValue.Number(scalar);
				case Text(scalar):
					value = JsonValue.Text(scalar);
				case ListStart:
					open.push(OpenContainer(false));
					continue;
				case ObjectStart:
					open.push(OpenContainer(true));
					continue;
				case Name(name):
					open[open.length - 1].name = name;
					continue;
				case ListEnd:
					value = List(close(open).items);
				case ObjectEnd:
					value = Object(JsonObject.ofDistinct(close(open).fields));
				case Failed(_):
					return null;
				case End:
					throw Exception('the JSON reader read $token where a value starts');
			}
			if (open.length == 0)
				return value;
			open[open.length - 1].add(value);
		}
	}

	static function close(open:Array<OpenContainer>):OpenContainer {
		var closed = open[open.length - 1];
		open.pop();
		return closed;
	}
}

/** An array or object being read: its items, or its fields and the name of the one whose value comes next. */
private class OpenContainer {
	public final items:Array<JsonValue> = [];
	public final fields:Array<JsonField> = [];
	public var name = "";

	final isObject:Bool;

	public function new(isObject:Bool)
		this.isObject = isObject;

	public function add(value:JsonValue):Void {
		if (isObject)
			fields.push(JsonField(name, value));
		else
			items.push(value);
	}
}

/** Writes values with a stack of open arrays and objects instead of calls, so their depth needs no call stack. */
private class JsonWriter {
	final output = StringBuilder();
	final indent:String;

	public function new(indent:String)
		this.indent = indent;

	public function toString():String
		return output.toString();

	public function write(value:JsonValue):Void {
		var open:Array<WriteFrame> = [];
		while (true) {
			switch value {
				case List(items) if (items.length > 0):
					output.appendChar("[".code);
					open.push(WriteFrame(items, null));
				case Object(fields) if (fields.length > 0):
					output.appendChar("{".code);
					open.push(WriteFrame([], fields));
				case _:
					writeLeaf(value);
			}
			// Close the containers that have ended; the next value is the next item of the innermost one left.
			var frame:Null<WriteFrame> = null;
			while (open.length > 0) {
				var top = open[open.length - 1];
				if (top.position < top.length) {
					frame = top;
					break;
				}
				open.pop();
				line(open.length);
				output.appendChar(top.fields == null ? "]".code : "}".code);
			}
			if (frame == null)
				return;
			if (frame.position > 0)
				output.appendChar(",".code);
			line(open.length);
			var fields = frame.fields;
			if (fields == null)
				value = frame.items[frame.position++];
			else {
				var field = fields.fieldAt(frame.position++);
				quote(field.name);
				output.append(indent.isEmpty() ? ":" : ": ");
				value = field.value;
			}
		}
	}

	/** A value with no items to write: a scalar, or an empty array or object. */
	function writeLeaf(value:JsonValue):Void {
		switch value {
			case Null:
				output.append("null");
			case Bool(value):
				output.append(value ? "true" : "false");
			case Integer(value):
				output.append('$value');
			case Number(value):
				if (!value.isFinite())
					throw Exception('$value is not a number JSON can write');
				var text = '$value';
				output.append(text);
				if (text.find(".") == null && text.find("e") == null && text.find("E") == null)
					output.append(".0");
			case Text(value):
				quote(value);
			case List(_):
				output.append("[]");
			case Object(_):
				output.append("{}");
		}
	}

	function line(depth:Int):Void {
		if (indent.isEmpty())
			return;
		output.appendChar("\n".code);
		for (_ in 0...depth)
			output.append(indent);
	}

	function quote(text:String):Void {
		output.appendChar('"'.code);
		var cursor = std.text.TextCursor(text);
		var runStart = cursor.index();
		var escaped = false;
		while (!cursor.atEnd()) {
			var before = cursor.index();
			var code = cursor.advance();
			if (code >= 0x20 && code != '"'.code && code != "\\".code) continue;
			escaped = true;
			if (before != runStart) output.append(text.slice(runStart, before));
			if (code == '"'.code)
				output.append('\\"');
			else if (code == "\\".code)
				output.append("\\\\");
			else if (code == "\n".code)
				output.append("\\n");
			else if (code == "\r".code)
				output.append("\\r");
			else if (code == "\t".code)
				output.append("\\t");
			else if (code == 8)
				output.append("\\b");
			else if (code == 12)
				output.append("\\f");
			else {
				output.append("\\u00");
				output.appendChar(hexDigit(code >> 4));
				output.appendChar(hexDigit(code & 15));
			}
			runStart = cursor.index();
		}
		if (!escaped) output.append(text);
		else if (runStart != cursor.index()) output.append(cursor.sliceFrom(runStart));
		output.appendChar('"'.code);
	}

	static function hexDigit(value:Int):Int
		return value < 10 ? "0".code + value : "a".code + value - 10;
}

/** An array or object being written, and how many of its items are written. */
private class WriteFrame {
	public final length:Int;
	public var position = 0;

	public function new(public final items:Array<JsonValue>, public final fields:Null<JsonObject>) {
		length = fields == null ? items.length : fields.length;
	}
}
