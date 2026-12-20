package std.json;

import std.bytes.Bytes;
import std.encoding.Base64;
import std.text.Format;
import std.text.TextCursor;

private enum abstract JsonCodecContainer(Int) {
	var ArrayValues;
	var ObjectMembers;
}

private class JsonCodecWriteFrame {
	public var remaining:Int;

	public function new(public final kind:JsonCodecContainer, public final size:Int) {
		this.remaining = size;
	}
}

/**
 * Writes one value as plain JSON, event by event: what the `std.json.Json.encode` codecs the compiler generates call.
 * A container's header gives how many items follow.
 */
internal class JsonCodecWriter {
	final maxBytes:Int;
	final output = std.text.StringBuilder();
	final frames:Array<JsonCodecWriteFrame> = [];
	var hasRoot:Bool = false;

	/** A writer refusing output over `maxBytes` bytes. */
	public function new(?maxBytes:Int = 16 * 1024 * 1024) {
		if (maxBytes < 0)
			throw Exception("JSON writer limit cannot be negative");
		this.maxBytes = maxBytes;
	}

	function beginValue(stringValue:Bool):Void {
		if (frames.length == 0) {
			if (hasRoot)
				throw Exception("JSON writer has more than one root value");
			hasRoot = true;
			return;
		}
		var frame = frames[frames.length - 1];
		switch frame.kind {
			case ArrayValues:
				if (frame.remaining != frame.size)
					output.append(",");
			case ObjectMembers:
				if (frame.remaining % 2 == 0) {
					if (!stringValue)
						throw Exception("JSON object key must be a string");
					if (frame.remaining != frame.size)
						output.append(",");
				} else
					output.append(":");
		}
		frame.remaining--;
	}

	function endValue():Void {
		while (frames.length > 0) {
			var frame = frames[frames.length - 1];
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

	/** Writes `value` as a JSON string key for `Map<Int, V>`. */
	public function writeIntKey(value:Int):Void
		writeString('$value');

	/** Writes `value` as a plain JSON integer. */
	public function writeInt64(value:Int64):Void
		writeLiteral('$value');

	/** Writes `value` as a JSON number. Throws for NaN or infinity, which plain JSON cannot represent. */
	public function writeFloat(value:Float):Void {
		if (!value.isFinite())
			throw Exception('$value is not a number JSON can write');
		writeLiteral('$value');
	}

	/** Writes `value` as a JSON string. Throws for null: write `writeNil` instead. */
	public function writeString(value:String):Void {
		if (value == null)
			throw Exception("JSON string cannot be null; writeNil instead");
		beginValue(true);
		output.append('"');
		// Every escaped character is ASCII: the runs between them are appended whole.
		var cursor = TextCursor(value), start = cursor.index();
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

	/** Writes `value` as a base64 JSON string. Throws for null. */
	public function writeBinary(value:Bytes):Void {
		if (value == null)
			throw Exception("JSON binary value cannot be null; writeNil instead");
		writeString(Base64.encode(value));
	}

	/** Writes pre-formatted JSON text (such as `Json.print(value)`) as one value. */
	public function writeRawJson(text:String):Void
		writeLiteral(text);

	/** Starts an array of `count` items, which the next `count` writes are. */
	public function writeArrayHeader(count:Int):Void
		open(count, ArrayValues);

	/** Starts a map of `count` entries, written as a JSON object `{...}`. */
	public function writeMapHeader(count:Int):Void
		open(count, ObjectMembers);

	/** Starts an object of `count` fields, each written as its string name, then its value. */
	public function writeObjectHeader(count:Int):Void
		open(count, ObjectMembers);

	function open(count:Int, kind:JsonCodecContainer):Void {
		if (count < 0 || count > 1000000)
			throw Exception("JSON container count exceeds limit");
		beginValue(false);
		output.append(kind == ObjectMembers ? "{" : "[");
		if (count == 0) {
			output.append(kind == ObjectMembers ? "}" : "]");
			endValue();
		} else
			frames.push(JsonCodecWriteFrame(kind, kind == ArrayValues ? count : count * 2));
	}

	/** The JSON text. Throws when the value is incomplete, or the text is over the writer's limit. */
	public function getString():String {
		if (!hasRoot || frames.length != 0)
			throw Exception("JSON value is incomplete");
		var result = output.toString();
		if (result.byteLength() > maxBytes)
			throw Exception("JSON output exceeds configured limit");
		return result;
	}
}
