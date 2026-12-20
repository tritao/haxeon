package std.json;

import std.bytes.Bytes;
import std.encoding.Base64;
import std.wire.WireError;
import std.wire.WireFailure;

private enum JsonCodecFrameKind {
	/** `[item, ...]`. */
	Items;

	/** `{"name": value, ...}`, a record or map. */
	Fields;
}

private class JsonCodecReadFrame {
	public final kind:JsonCodecFrameKind;
	public var items:Int = 0;

	public function new(kind:JsonCodecFrameKind)
		this.kind = kind;
}

private class OpenJsonValueContainer {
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

/**
 * Reads one value from plain JSON as it streams past, event by event, within limits: what the `std.json.Json.decode`
 * codecs the compiler generates call.
 */
internal class JsonCodecReader {
	final reader:JsonReader;
	final maxContainer:Int;
	final maxDepth:Int;
	final frames:Array<JsonCodecReadFrame> = [];

	/** Buffered tokens pushed in reverse order when peeking an internally-tagged object's discriminator. */
	final replay:Array<JsonToken> = [];

	var pending:Null<JsonToken> = null;
	var consumed:Bool = false;

	public function new(source:String, ?maxContainer:Int = 1000000, ?maxDepth:Int = 64,
			?maxBytes:Int = 16 * 1024 * 1024) {
		if (source == null || maxContainer < 0 || maxDepth < 0 || maxBytes < 0)
			throw Exception("Invalid JSON input or limits");
		if (source.byteLength() > maxBytes)
			throw WireFailure(LimitExceeded("JSON input exceeds configured limit"));
		reader = JsonReader(source, maxDepth);
		this.maxContainer = maxContainer;
		this.maxDepth = maxDepth;
	}

	function peek():JsonToken {
		var token = pending;
		if (token == null) {
			if (replay.length > 0) {
				token = replay[replay.length - 1];
				replay.pop();
			} else
				token = reader.next();
			pending = token;
		}
		return switch token {
			case Failed(error): throw WireFailure(Malformed('Invalid JSON: $error'));
			case _: token;
		}
	}

	function take():JsonToken {
		var token = peek();
		pending = null;
		return token;
	}

	function takeValue():JsonToken {
		if (frames.length == 0 && consumed)
			throw WireFailure(Malformed("JSON value has ended"));
		var token = take();
		switch token {
			case ListEnd, ObjectEnd, End:
				throw WireFailure(Malformed("JSON container has ended"));
			case _:
		}
		if (frames.length == 0)
			consumed = true;
		return token;
	}

	public function atEnd():Bool
		return consumed && frames.length == 0;

	public function requireEnd():Void {
		if (!atEnd() || !take().match(End))
			throw WireFailure(TrailingData);
	}

	public function isNil():Bool
		return peek().match(Null);

	public function isString():Bool
		return peek().match(Text(_) | Name(_));

	public function isObject():Bool
		return peek().match(ObjectStart);

	public function readNil():Void
		if (!takeValue().match(Null))
			throw WireFailure(Malformed("Expected JSON null"));

	public function readBool():Bool
		return switch takeValue() {
			case Bool(value): value;
			case _: throw WireFailure(Malformed("Expected JSON boolean"));
		}

	public function readInt():Int
		return switch takeValue() {
			case Integer(value) if (value >= -2147483648 && value <= 2147483647): value.toInt();
			case Name(key):
				switch Int.parse(key) {
					case Ok(value): value;
					case Err(_): throw WireFailure(Malformed("Expected JSON integer key"));
				}
			case _: throw WireFailure(Malformed("Expected JSON integer"));
		}

	public function readInt64():Int64
		return switch takeValue() {
			case Integer(value): value;
			case _: throw WireFailure(Malformed("Expected JSON Int64"));
		}

	public function readFloat():Float
		return switch takeValue() {
			case Number(value): value;
			case Integer(value): value.toFloat();
			case _: throw WireFailure(Malformed("Expected JSON float"));
		}

	public function readString():String
		return switch takeValue() {
			case Text(value) | Name(value): value;
			case _: throw WireFailure(Malformed("Expected JSON string"));
		}

	public function readBinary():Bytes {
		return switch Base64.decode(readString()) {
			case Ok(bytes): bytes;
			case Err(_): throw WireFailure(Malformed("Invalid base64 in JSON binary"));
		}
	}

	public function readArrayHeader():Int
		return open(false, Items, "Expected JSON array");

	public function readMapHeader():Int
		return open(true, Fields, "Expected JSON object for map");

	public function readObjectHeader():Int
		return open(true, Fields, "Expected JSON object");

	function open(object:Bool, kind:JsonCodecFrameKind, expected:String):Int {
		var opened = switch takeValue() {
			case ObjectStart: object;
			case ListStart: !object;
			case _: false;
		}
		if (!opened)
			throw WireFailure(Malformed(expected));
		if (frames.length >= maxDepth)
			throw WireFailure(LimitExceeded("JSON nesting exceeds configured limit"));
		frames.push(JsonCodecReadFrame(kind));
		return 0;
	}

	public function hasItem():Bool {
		if (frames.length == 0)
			throw Exception("no container is open");
		var frame = frames[frames.length - 1];
		var more = switch [frame.kind, peek()] {
			case [Items, ListEnd] | [Fields, ObjectEnd]:
				take();
				frames.pop();
				false;
			case _: true;
		}
		if (more && ++frame.items > maxContainer)
			throw WireFailure(LimitExceeded("JSON container exceeds configured limit"));
		return more;
	}

	/**
	 * Scans the upcoming JSON object for string field `tagField`, buffers the object's tokens for replay, and returns
	 * the tag value so the caller can dispatch and then read the object normally.
	 */
	public function peekTag(tagField:String):String {
		if (frames.length == 0 && consumed)
			throw WireFailure(Malformed("JSON value has ended"));
		var first = take();
		if (!first.match(ObjectStart))
			throw WireFailure(Malformed("Expected JSON object for tagged enum"));
		var captured:Array<JsonToken> = [first];
		var depth = 1;
		var tagValue:Null<String> = null;
		while (depth > 0) {
			var token = take();
			captured.push(token);
			if (depth == 1) {
				switch token {
					case Name(name) if (name == tagField):
						var valueToken = take();
						captured.push(valueToken);
						switch valueToken {
							case Text(v): tagValue = v;
							case _: throw WireFailure(Malformed('Expected string for tag field "$tagField"'));
						}
						continue;
					case _:
				}
			}
			switch token {
				case ObjectStart, ListStart: depth++;
				case ObjectEnd, ListEnd: depth--;
				case End: throw WireFailure(Malformed("Unexpected end of JSON object"));
				case _:
			}
		}
		var result = tagValue;
		if (result == null)
			throw WireFailure(Malformed('Missing tag field "$tagField"'));
		var index = captured.length;
		while (index-- > 0)
			replay.push(captured[index]);
		return result;
	}

	/** Reads the next complete JSON value into a `JsonValue` tree. */
	public function readJsonValue():JsonValue {
		var open:Array<OpenJsonValueContainer> = [];
		var first = true;
		while (true) {
			var token = first ? takeValue() : take();
			first = false;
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
					open.push(OpenJsonValueContainer(false));
					continue;
				case ObjectStart:
					open.push(OpenJsonValueContainer(true));
					continue;
				case Name(name):
					open[open.length - 1].name = name;
					continue;
				case ListEnd:
					var closed = open[open.length - 1];
					open.pop();
					value = List(closed.items);
				case ObjectEnd:
					var closed = open[open.length - 1];
					open.pop();
					value = Object(JsonObject.ofDistinct(closed.fields));
				case End, Failed(_):
					throw WireFailure(Malformed("Unexpected end of JSON value"));
			}
			if (open.length == 0)
				return value;
			open[open.length - 1].add(value);
		}
	}

	/** Skips what comes next, with all it contains. */
	public function skip():Void {
		var first = takeValue();
		if (replay.length == 0 && pending == null) {
			switch reader.skipValue(first) {
				case Failed(error): throw WireFailure(Malformed('Invalid JSON: $error'));
				case _:
			}
			return;
		}
		switch first {
			case ObjectStart, ListStart:
				var depth = 1;
				while (depth > 0)
					switch take() {
						case ObjectStart, ListStart: depth++;
						case ObjectEnd, ListEnd: depth--;
						case End: throw WireFailure(Malformed("Unexpected end of JSON value"));
						case _:
					}
			case _:
		}
	}
}
