// @lint:off unused-imports: codec reader/writer and wire failure types are preloaded for compiler-generated Json.encode/decode
package std.json;

import std.json.JsonCodecReader;
import std.json.JsonCodecWriter;
import std.json.JsonReader;
import std.json.JsonWriter;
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
	JsonTree.write(writer, value);
	return writer.toString();
}

/** Encodes a value as plain JSON. Haxeon generates the codec for the value's concrete type. */
extern function encode<T>(value:T):String;

/** Decodes one plain JSON value, or gives why the source is not one. Haxeon generates the codec from the expected result type. */
extern function decode<T>(text:String):Result<T, WireError>;

/** Reads and writes values with a stack of open arrays and objects instead of calls, so their depth needs no call stack. */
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

	public static function write(writer:JsonWriter, value:JsonValue):Void {
		var open:Array<WriteFrame> = [];
		while (true) {
			switch value {
				case Null:
					writer.nil();
				case Bool(scalar):
					writer.bool(scalar);
				case Integer(scalar):
					writer.int64(scalar);
				case Number(scalar):
					writeNumber(writer, scalar);
				case Text(scalar):
					writer.string(scalar);
				case List(items):
					writer.beginArray();
					open.push(WriteFrame(items, null));
				case Object(fields):
					writer.beginObject();
					open.push(WriteFrame([], fields));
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
				if (top.fields == null)
					writer.endArray();
				else
					writer.endObject();
			}
			if (frame == null)
				return;
			var fields = frame.fields;
			if (fields == null)
				value = frame.items[frame.position++];
			else {
				var field = fields.fieldAt(frame.position++);
				writer.name(field.name);
				value = field.value;
			}
		}
	}

	/** A `Number` reads back as one, so a whole one gets a fraction. */
	static function writeNumber(writer:JsonWriter, value:Float):Void {
		if (!value.isFinite())
			throw Exception('$value is not a number JSON can write');
		// Only a whole number's text can have neither a fraction nor an exponent.
		if (value.floor() != value) {
			writer.float(value);
			return;
		}
		var text = '$value';
		var marked = text.find(".") != null || text.find("e") != null || text.find("E") != null;
		writer.raw(marked ? text : '$text.0');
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

/** An array or object being written, and how many of its items are written. */
private class WriteFrame {
	public final length:Int;
	public var position = 0;

	public function new(public final items:Array<JsonValue>, public final fields:Null<JsonObject>) {
		length = fields == null ? items.length : fields.length;
	}
}
