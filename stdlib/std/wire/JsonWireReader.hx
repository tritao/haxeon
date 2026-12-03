package std.wire;

import std.bytes.Bytes;
import std.encoding.Base64;
import std.json.JsonReader;
import std.json.JsonToken;
import std.math.Constants;
import std.text.Numbers;

/** What a container open in a `JsonWireReader` is written as. */
private enum JsonWireFrameKind {
	/** `[item, ...]`. */
	Items;

	/** `[[key, value], ...]`, a map. */
	Pairs;

	/** `{"name": value, ...}`, a record. */
	Fields;
}

private class JsonWireReadFrame {
	public final kind:JsonWireFrameKind;

	/** How many items `hasItem` has answered true for. */
	public var items:Int = 0;

	/** In a map, whether a pair's `[` has been read and its `]` not yet. */
	public var inPair:Bool = false;

	public function new(kind:JsonWireFrameKind)
		this.kind = kind;
}

/**
 * Reads one value from the JSON wire envelope as it streams past, event by event, as `MessagePackReader` reads
 * MessagePack, within limits. It builds no tree: each read takes the next token of a `JsonReader`.
 */
class JsonWireReader {
	final reader:JsonReader;
	final maxContainer:Int;
	final maxDepth:Int;
	final frames:Array<JsonWireReadFrame> = [];
	var pending:Null<JsonToken> = null;
	var consumed:Bool = false;

	/**
	 * A reader of the JSON wire envelope `source`, `{"version": 1, "value": ...}` with `version` first, refusing more
	 * than `maxContainer` items in a container, `maxDepth` levels of nesting, or `maxBytes` bytes of text. It fails the
	 * decode with a `WireFailure` when `source` is not such an envelope or is over a limit.
	 */
	public function new(source:String, ?maxContainer:Int = 1000000, ?maxDepth:Int = 64,
			?maxBytes:Int = 16 * 1024 * 1024) {
		if (source == null || maxContainer < 0 || maxDepth < 0 || maxBytes < 0)
			throw new Exception("Invalid JSON wire input or limits");
		if (source.byteLength() > maxBytes)
			throw new WireFailure(LimitExceeded("JSON input exceeds configured limit"));
		// The envelope's object is one level more than the value's.
		reader = new JsonReader(source, maxDepth + 1);
		this.maxContainer = maxContainer;
		this.maxDepth = maxDepth;
		var envelope = take().match(ObjectStart) && take().match(Name("version")) && take().match(Integer(1))
			&& take().match(Name("value"));
		if (!envelope)
			throw new WireFailure(Malformed("Unsupported JSON wire version or missing value"));
	}

	function peek():JsonToken {
		var token = pending;
		if (token == null) {
			token = reader.next();
			pending = token;
		}
		return switch token {
			case Failed(error): throw new WireFailure(Malformed('Invalid JSON: $error'));
			case _: token;
		}
	}

	function take():JsonToken {
		var token = peek();
		pending = null;
		return token;
	}

	/** The next token, which starts a value: a container's end there means it had fewer items than were read. */
	function takeValue():JsonToken {
		if (frames.length == 0 && consumed)
			throw new WireFailure(Malformed("JSON wire value has ended"));
		var token = take();
		switch token {
			case ListEnd, ObjectEnd, End:
				throw new WireFailure(Malformed("JSON wire container has ended"));
			case _:
		}
		if (frames.length == 0)
			consumed = true;
		return token;
	}

	/** Whether the whole value has been read. */
	public function atEnd():Bool
		return consumed && frames.length == 0;

	/** Fails the decode with `TrailingData` unless the value is consumed: a decoded value must be the whole input. */
	public function requireEnd():Void {
		if (!atEnd() || !take().match(ObjectEnd) || !take().match(End))
			throw new WireFailure(TrailingData);
	}

	/** Whether what comes next is null. */
	public function isNil():Bool
		return peek().match(Null);

	/** Whether what comes next is a string. */
	public function isString():Bool
		return peek().match(Text(_) | Name(_));

	/** Whether what comes next is an object. */
	public function isObject():Bool
		return peek().match(ObjectStart);

	/** Reads a null; fails the decode with a `WireFailure` when what comes next is not one. */
	public function readNil():Void
		if (!takeValue().match(Null))
			throw new WireFailure(Malformed("Expected JSON null"));

	/** Reads a boolean; fails the decode with a `WireFailure` when what comes next is not one. */
	public function readBool():Bool
		return switch takeValue() {
			case Bool(value): value;
			case _: throw new WireFailure(Malformed("Expected JSON boolean"));
		}

	/**
	 * Reads an integer, or a record's field key written `"id:name"` as its id; fails the decode with a `WireFailure`
	 * when what comes next is neither.
	 */
	public function readInt():Int
		return switch takeValue() {
			case Integer(value) if (value >= -2147483648 && value <= 2147483647): value.toInt();
			case Text(key) | Name(key):
				var colon = key.find(":");
				switch Numbers.parseInt(colon == null ? key : key.slice(key.startIndex(), colon)) {
					case Ok(id): id;
					case Err(_): throw new WireFailure(Malformed("Expected JSON wire integer key"));
				}
			case _: throw new WireFailure(Malformed("Expected JSON integer"));
		}

	/**
	 * Reads a 64-bit integer: a JSON integer, or a string `"i64:..."`, as `JsonWireWriter` writes one. It fails the
	 * decode with a `WireFailure` when what comes next is neither.
	 */
	public function readInt64():Int64
		return switch takeValue() {
			case Integer(value): value;
			case Text(encoded) if (encoded.startsWith("i64:")):
				switch Numbers.parseInt64(encoded.removePrefix("i64:")) {
					case Ok(value): value;
					case Err(_): throw new WireFailure(Malformed("Expected JSON Int64"));
				}
			case _: throw new WireFailure(Malformed("Expected JSON Int64"));
		}

	/**
	 * Reads a number, or `"float:NaN"`, `"float:+Infinity"` or `"float:-Infinity"`; fails the decode with a
	 * `WireFailure` when what comes next is none of these.
	 */
	public function readFloat():Float
		return switch takeValue() {
			case Number(value): value;
			case Integer(value): value.toFloat();
			case Text("float:NaN"): Constants.NaN;
			case Text("float:+Infinity"): Constants.POSITIVE_INFINITY;
			case Text("float:-Infinity"): Constants.NEGATIVE_INFINITY;
			case _: throw new WireFailure(Malformed("Expected JSON float"));
		}

	/** Reads a string, a record's field name included; fails the decode with a `WireFailure` when it is not one. */
	public function readString():String
		return switch takeValue() {
			case Text(value) | Name(value): value;
			case _: throw new WireFailure(Malformed("Expected JSON string"));
		}

	/**
	 * Reads bytes, written as a string `"base64:..."`; fails the decode with a `WireFailure` when what comes next is
	 * not one.
	 */
	public function readBinary():Bytes {
		var encoded = readString();
		if (!encoded.startsWith("base64:"))
			throw new WireFailure(Malformed("Expected JSON binary"));
		return switch Base64.decode(encoded.removePrefix("base64:")) {
			case Ok(bytes): bytes;
			case Err(_): throw new WireFailure(Malformed("Invalid base64 in JSON binary"));
		}
	}

	/**
	 * Enters the array that comes next; its items are read while `hasItem()` answers true. Answers 0, as JSON does not
	 * write how many items follow: the size hint `MessagePackReader` gives where it knows. It fails the decode with a
	 * `WireFailure` when what comes next is not an array.
	 */
	public function readArrayHeader():Int
		return open(false, Items, "Expected JSON wire array");

	/**
	 * Enters the map that comes next, written as an array of `[key, value]` pairs; while `hasItem()` answers true, an
	 * entry follows, read as its key, then its value. Answers 0, as `readArrayHeader` does.
	 */
	public function readMapHeader():Int
		return open(false, Pairs, "Expected JSON wire map");

	/**
	 * Enters the object that comes next; while `hasItem()` answers true, a field follows, read as its name, then its
	 * value. Answers 0, as `readArrayHeader` does. It fails the decode with a `WireFailure` when what comes next is not
	 * an object.
	 */
	public function readObjectHeader():Int
		return open(true, Fields, "Expected JSON wire object");

	function open(object:Bool, kind:JsonWireFrameKind, expected:String):Int {
		var opened = switch takeValue() {
			case ObjectStart: object;
			case ListStart: !object;
			case _: false;
		}
		if (!opened)
			throw new WireFailure(Malformed(expected));
		if (frames.length >= maxDepth)
			throw new WireFailure(LimitExceeded("JSON wire nesting exceeds configured limit"));
		frames.push(new JsonWireReadFrame(kind));
		return 0;
	}

	/**
	 * Whether the container entered last has another item; answering false, it reads the container's end and leaves
	 * it. Every container is read this way to its end, so one with more items than its reader took fails the decode.
	 */
	public function hasItem():Bool {
		if (frames.length == 0)
			throw new Exception("JsonWireReader.hasItem: no container is open");
		var frame = frames[frames.length - 1];
		if (frame.inPair) {
			if (!take().match(ListEnd))
				throw new WireFailure(Malformed("Invalid JSON wire map pair"));
			frame.inPair = false;
		}
		var more = switch [frame.kind, peek()] {
			case [Items | Pairs, ListEnd] | [Fields, ObjectEnd]:
				take();
				frames.pop();
				false;
			case [Pairs, ListStart]:
				take();
				frame.inPair = true;
				true;
			case [Pairs, _]:
				throw new WireFailure(Malformed("Invalid JSON wire map pair"));
			case _: true;
		}
		if (more && ++frame.items > maxContainer)
			throw new WireFailure(LimitExceeded("JSON wire container exceeds configured limit"));
		return more;
	}

	/** Skips what comes next, with all it contains. */
	public function skip():Void
		switch reader.skipValue(takeValue()) {
			case Failed(error): throw new WireFailure(Malformed('Invalid JSON: $error'));
			case _:
		}
}
