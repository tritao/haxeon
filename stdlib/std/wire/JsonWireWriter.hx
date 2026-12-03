package std.wire;

import std.bytes.Bytes;
import std.encoding.Base64;
import std.math.Constants;
import std.text.Format;
import std.text.TextCursor;

private enum abstract JsonWireContainer(Int) {
	var ArrayValues;
	var MapPairs;
	var ObjectMembers;
}

private class JsonWireWriteFrame {
	public final kind:JsonWireContainer;
	public final size:Int;
	public var remaining:Int;

	public function new(kind:JsonWireContainer, size:Int) {
		this.kind = kind;
		this.size = size;
		this.remaining = size;
	}
}

/**
 * Writes one value as the JSON wire envelope, `{"version": 1, "value": ...}`, event by event: what the JSON codecs the
 * compiler generates call, and what a `JsonWireCodec` writes with. A container's header gives how many items follow.
 */
class JsonWireWriter {
	final maxBytes:Int;
	final output = new std.text.StringBuilder();
	final frames:Array<JsonWireWriteFrame> = [];
	var hasRoot:Bool = false;

	/** A writer refusing output over `maxBytes` bytes. */
	public function new(?maxBytes:Int = 16 * 1024 * 1024) {
		if (maxBytes < 0)
			throw new Exception("JSON writer limit cannot be negative");
		this.maxBytes = maxBytes;
		output.append('{"version":1,"value":');
	}

	function beginValue(stringValue:Bool):Void {
		if (frames.length == 0) {
			if (hasRoot)
				throw new Exception("JSON writer has more than one root value");
			hasRoot = true;
			return;
		}
		var frame = frames[frames.length - 1];
		switch frame.kind {
			case ArrayValues:
				if (frame.remaining != frame.size)
					output.append(",");
			case MapPairs, ObjectMembers:
				if (frame.remaining % 2 == 0) {
					if (frame.kind == ObjectMembers && !stringValue)
						throw new Exception("JSON object key must be a string");
					if (frame.remaining != frame.size)
						output.append(",");
					if (frame.kind == MapPairs)
						output.append("[");
				} else
					output.append(frame.kind == ObjectMembers ? ":" : ",");
		}
		frame.remaining--;
	}

	function endValue():Void {
		while (frames.length > 0) {
			var frame = frames[frames.length - 1];
			if (frame.kind == MapPairs && frame.remaining % 2 == 0)
				output.append("]");
			if (frame.remaining != 0)
				return;
			output.append(frame.kind == ObjectMembers ? "}" : "]");
			frames.pop();
		}
	}

	function writeLiteral(value:String):Void {
		beginValue(false);
		output.append(value);
		endValue();
	}

	/** Writes null. */
	public function writeNil():Void
		writeLiteral("null");

	/** Writes `value`. */
	public function writeBool(value:Bool):Void
		writeLiteral(value ? "true" : "false");

	/** Writes `value` as a JSON integer. */
	public function writeInt(value:Int):Void
		writeLiteral('$value');

	/** Writes `value` as a string `"i64:..."`, which a JSON number could not hold exactly. */
	public function writeInt64(value:haxe.Int64):Void
		writeString("i64:" + haxe.Int64.toStr(value));

	/**
	 * Writes `value` as a JSON number, or as `"float:NaN"`, `"float:+Infinity"` or `"float:-Infinity"`, which JSON has
	 * no number for.
	 */
	public function writeFloat(value:Float):Void {
		if (value.isNaN())
			writeString("float:NaN");
		else if (value == Constants.POSITIVE_INFINITY)
			writeString("float:+Infinity");
		else if (value == Constants.NEGATIVE_INFINITY)
			writeString("float:-Infinity");
		else
			writeLiteral('$value');
	}

	/** Writes `value` as a JSON string. Throws for null: write `writeNil` instead. */
	public function writeString(value:String):Void {
		if (value == null)
			throw new Exception("JSON wire string cannot be null; writeNil instead");
		beginValue(true);
		output.append('"');
		// Every escaped character is ASCII: the runs between them are appended whole.
		var cursor = new TextCursor(value), start = cursor.index();
		while (!cursor.atEnd()) {
			var at = cursor.index(),
				code = cursor.advance(),
				escaped:Null<String> = switch code {
					case 34: '\\"';
					case 92: '\\\\';
					case 8: '\\b';
					case 9: '\\t';
					case 10: '\\n';
					case 12: '\\f';
					case 13: '\\r';
					default: code < 32 ? '\\u00' + Format.hex(code, 2) : null;
				};
			if (escaped == null)
				continue;
			output.append(value.slice(start, at));
			output.append(escaped);
			start = cursor.index();
		}
		output.append(value.slice(start));
		output.append('"');
		endValue();
	}

	/** Writes `value` as a string `"base64:..."`. Throws for null. */
	public function writeBinary(value:Bytes):Void {
		if (value == null)
			throw new Exception("JSON wire binary value cannot be null; writeNil instead");
		writeString("base64:" + Base64.encode(value));
	}

	/** Writes an object field's name: `"id:name"`, its wire id and its source name. */
	public function writeFieldKey(id:Int, name:String):Void
		writeString('$id:$name');

	/** Starts an array of `count` items, which the next `count` writes are. */
	public function writeArrayHeader(count:Int):Void
		open(count, ArrayValues);

	/** Starts a map of `count` entries, each written as its key, then its value. */
	public function writeMapHeader(count:Int):Void
		open(count, MapPairs);

	/** Starts an object of `count` fields, each written as `writeFieldKey`, then its value. */
	public function writeObjectHeader(count:Int):Void
		open(count, ObjectMembers);

	function open(count:Int, kind:JsonWireContainer):Void {
		if (count < 0 || count > 1000000)
			throw new Exception("JSON container count exceeds limit");
		beginValue(false);
		output.append(kind == ObjectMembers ? "{" : "[");
		if (count == 0) {
			output.append(kind == ObjectMembers ? "}" : "]");
			endValue();
		} else
			frames.push(new JsonWireWriteFrame(kind, kind == ArrayValues ? count : count * 2));
	}

	/** The envelope's text. Throws when the value is incomplete, or the text is over the writer's limit. */
	public function getString():String {
		if (!hasRoot || frames.length != 0)
			throw new Exception("JSON value is incomplete");
		var result = output.toString() + "}";
		if (result.byteLength() > maxBytes)
			throw new Exception("JSON output exceeds configured limit");
		return result;
	}
}
