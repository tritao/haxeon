package std.json;

import std.bytes.Bytes;
import std.encoding.Base64;
import std.wire.Utf8Order;

/**
 * Writes one value as plain JSON, event by event: what the `std.json.Json.encode` codecs the compiler generates call.
 * A container's header gives how many items follow.
 */
internal class JsonCodecWriter {
	final maxBytes:Int;
	final output = std.text.StringBuilder();
	var hasRoot:Bool = false;

	/** How many arrays and objects are open. The fields below are the innermost one's. */
	var depth = 0;

	/** How many values it still takes; an object takes two for a field, its name first. */
	var remaining = 0;

	var isObject = false;

	/** Whether nothing was written in it yet. */
	var isEmpty = true;

	/** The same of the containers around it, `remaining * 2` and 1 for an object; none is empty. */
	var outer:Null<Array<Int>> = null;

	/** A writer refusing output over `maxBytes` bytes. */
	public function new(?maxBytes:Int = 16 * 1024 * 1024) {
		if (maxBytes < 0)
			throw Exception("JSON writer limit cannot be negative");
		this.maxBytes = maxBytes;
	}

	function beginValue(stringValue:Bool):Void {
		if (depth == 0) {
			if (hasRoot)
				throw Exception("JSON writer has more than one root value");
			hasRoot = true;
			return;
		}
		if (isObject && remaining & 1 != 0)
			output.appendChar(":".code);
		else {
			if (isObject && !stringValue)
				throw Exception("JSON object key must be a string");
			if (!isEmpty)
				output.appendChar(",".code);
			isEmpty = false;
		}
		remaining--;
	}

	function endValue():Void {
		while (depth > 0 && remaining == 0) {
			output.appendChar(isObject ? "}".code : "]".code);
			depth--;
			final around = outer?.pop();
			if (around != null) {
				remaining = around >> 1;
				isObject = around & 1 != 0;
				isEmpty = false;
			}
		}
	}

	function writeLiteral(value:String):Void {
		beginValue(false);
		output.append(value);
		endValue();
	}

	/** Orders the map keys this writer is given (`Utf8Order`). */
	public static function compareUtf8(left:String, right:String):Int
		return Utf8Order.compare(left, right);

	/** Writes null. */
	public function writeNil():Void
		writeLiteral("null");

	/** Writes `value`. */
	public function writeBool(value:Bool):Void
		writeLiteral(value ? "true" : "false");

	/** Writes `value` as a JSON integer. */
	public function writeInt(value:Int):Void
		writeInt64(value);

	/** Writes `value` as a JSON string key for `Map<Int, V>`. */
	public function writeIntKey(value:Int):Void
		writeString('$value');

	/** Writes `value` as a plain JSON integer. */
	public function writeInt64(value:Int64):Void {
		beginValue(false);
		output.appendInteger(value);
		endValue();
	}

	/** Writes `value` as a JSON number. Throws for NaN or infinity, which plain JSON cannot represent. */
	public function writeFloat(value:Float):Void {
		if (!value.isFinite())
			throw Exception('$value is not a number JSON can write');
		beginValue(false);
		output.appendNumber(value);
		endValue();
	}

	/** Writes `value` as a JSON string. Throws for null: write `writeNil` instead. */
	public function writeString(value:String):Void {
		if (value == null)
			throw Exception("JSON string cannot be null; writeNil instead");
		beginValue(true);
		output.appendJson(value, false);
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
		open(count, false);

	/** Starts a map of `count` entries, written as a JSON object `{...}`. */
	public function writeMapHeader(count:Int):Void
		open(count, true);

	/** Starts an object of `count` fields, each written as its string name, then its value. */
	public function writeObjectHeader(count:Int):Void
		open(count, true);

	function open(count:Int, isObject:Bool):Void {
		if (count < 0 || count > 1000000)
			throw Exception("JSON container count exceeds limit");
		beginValue(false);
		output.appendChar(isObject ? "{".code : "[".code);
		if (depth > 0) {
			final containers = outer ?? [];
			outer = containers;
			containers.push(remaining * 2 + (this.isObject ? 1 : 0));
		}
		depth++;
		this.isObject = isObject;
		remaining = isObject ? count * 2 : count;
		isEmpty = true;
		endValue();
	}

	/** The JSON text. Throws when the value is incomplete, or the text is over the writer's limit. */
	public function getString():String {
		if (!hasRoot || depth != 0)
			throw Exception("JSON value is incomplete");
		var result = output.toString();
		if (result.byteLength() > maxBytes)
			throw Exception("JSON output exceeds configured limit");
		return result;
	}
}
