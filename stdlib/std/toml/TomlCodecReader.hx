package std.toml;

import std.bytes.Bytes;
import std.encoding.Base64;
import std.toml.Toml;
import std.wire.WireError;
import std.wire.WireFailure;

private enum TomlCodecFrame {
	ArrayFrame(items:Array<TomlValue>, index:Int);
	TableFrame(table:TomlTable, index:Int, keyPending:Bool);
}

/**
 * Reads one value from a parsed TOML document, event by event, implementing the same reader protocol as
 * `JsonCodecReader`: what the `std.toml.Toml.decode` codecs the compiler generates call.
 */
internal class TomlCodecReader {
	final root:TomlValue;
	final maxContainer:Int;
	final maxDepth:Int;
	final frames:Array<TomlCodecFrame> = [];
	var consumed:Bool = false;

	public function new(source:String, ?maxContainer:Int = 1000000, ?maxDepth:Int = 64,
			?maxBytes:Int = 16 * 1024 * 1024) {
		if (source == null || maxContainer < 0 || maxDepth < 0 || maxBytes < 0)
			throw Exception("Invalid TOML input or limits");
		if (source.byteLength() > maxBytes)
			throw WireFailure(LimitExceeded("TOML input exceeds configured limit"));
		this.maxContainer = maxContainer;
		this.maxDepth = maxDepth;
		var depthLimit = maxDepth < 1 ? 1 : maxDepth;
		root = switch Toml.parse(source, depthLimit) {
			case Ok(table): TomlValue.Table(table);
			case Err(error): throw WireFailure(Malformed('Invalid TOML: $error'));
		}
	}

	function peekKey():Null<String> {
		if (frames.length == 0)
			return null;
		return switch frames[frames.length - 1] {
			case TableFrame(table, index, true): table.fieldAt(index - 1).name;
			case _: null;
		}
	}

	function takeKey():Null<String> {
		if (frames.length == 0)
			return null;
		return switch frames[frames.length - 1] {
			case TableFrame(table, index, true):
				frames[frames.length - 1] = TableFrame(table, index, false);
				table.fieldAt(index - 1).name;
			case _: null;
		}
	}

	function peekValue():TomlValue {
		if (frames.length == 0) {
			if (consumed)
				throw WireFailure(Malformed("TOML value has ended"));
			return root;
		}
		return switch frames[frames.length - 1] {
			case ArrayFrame(items, index): items[index - 1];
			case TableFrame(table, index, false): table.fieldAt(index - 1).value;
			case TableFrame(_, _, true): throw WireFailure(Malformed("Expected TOML key before value"));
		}
	}

	function takeValue():TomlValue {
		var value = peekValue();
		if (frames.length == 0)
			consumed = true;
		return value;
	}

	public function atEnd():Bool
		return consumed && frames.length == 0;

	public function requireEnd():Void {
		if (!atEnd())
			throw WireFailure(TrailingData);
	}

	public function isNil():Bool
		return false;

	public function isString():Bool {
		if (peekKey() != null)
			return true;
		return switch peekValue() {
			case String(_), DateTime(_): true;
			case _: false;
		}
	}

	public function isObject():Bool {
		if (peekKey() != null)
			return false;
		return peekValue().match(Table(_));
	}

	public function readNil():Void
		throw WireFailure(Malformed("TOML has no null value"));

	public function readBool():Bool
		return switch takeValue() {
			case Bool(value): value;
			case _: throw WireFailure(Malformed("Expected TOML boolean"));
		}

	public function readInt():Int {
		var key = takeKey();
		if (key != null)
			return switch Int.parse(key) {
				case Ok(value): value;
				case Err(_): throw WireFailure(Malformed("Expected TOML integer key"));
			}
		return switch takeValue() {
			case Integer(value) if (value >= -2147483648 && value <= 2147483647): value.toInt();
			case _: throw WireFailure(Malformed("Expected TOML integer"));
		}
	}

	public function readInt64():Int64
		return switch takeValue() {
			case Integer(value): value;
			case _: throw WireFailure(Malformed("Expected TOML Int64"));
		}

	public function readFloat():Float
		return switch takeValue() {
			case Float(value): value;
			case Integer(value): value.toFloat();
			case _: throw WireFailure(Malformed("Expected TOML float"));
		}

	public function readString():String {
		var key = takeKey();
		if (key != null)
			return key;
		return switch takeValue() {
			case String(value): value;
			case DateTime(value): value.toString();
			case _: throw WireFailure(Malformed("Expected TOML string"));
		}
	}

	public function readBinary():Bytes {
		return switch Base64.decode(readString()) {
			case Ok(bytes): bytes;
			case Err(_): throw WireFailure(Malformed("Invalid base64 in TOML binary"));
		}
	}

	public function readArrayHeader():Int {
		var items = switch takeValue() {
			case Array(list): list;
			case _: throw WireFailure(Malformed("Expected TOML array"));
		}
		if (items.length > maxContainer)
			throw WireFailure(LimitExceeded("TOML array exceeds configured limit"));
		if (frames.length >= maxDepth)
			throw WireFailure(LimitExceeded("TOML nesting exceeds configured limit"));
		frames.push(ArrayFrame(items, 0));
		return items.length;
	}

	public function readMapHeader():Int
		return openTable("Expected TOML table for map");

	public function readObjectHeader():Int
		return openTable("Expected TOML table");

	function openTable(expected:String):Int {
		var table = switch takeValue() {
			case Table(fields): fields;
			case _: throw WireFailure(Malformed(expected));
		}
		if (table.length > maxContainer)
			throw WireFailure(LimitExceeded("TOML table exceeds configured limit"));
		if (frames.length >= maxDepth)
			throw WireFailure(LimitExceeded("TOML nesting exceeds configured limit"));
		frames.push(TableFrame(table, 0, false));
		return table.length;
	}

	public function hasItem():Bool {
		if (frames.length == 0)
			throw Exception("no container is open");
		var top = frames.length - 1;
		return switch frames[top] {
			case ArrayFrame(items, index):
				if (index < items.length) {
					frames[top] = ArrayFrame(items, index + 1);
					true;
				} else {
					frames.pop();
					false;
				}
			case TableFrame(table, index, _):
				if (index < table.length) {
					frames[top] = TableFrame(table, index + 1, true);
					true;
				} else {
					frames.pop();
					false;
				}
		}
	}

	/** Peeks the upcoming TOML table for string field `tagField` without consuming the table. */
	public function peekTag(tagField:String):String {
		var table = switch peekValue() {
			case Table(fields): fields;
			case _: throw WireFailure(Malformed("Expected TOML table for tagged enum"));
		}
		var tag = table.string(tagField);
		if (tag == null)
			throw WireFailure(Malformed('Missing or non-string tag field "$tagField"'));
		return tag;
	}

	/** Skips the current value (or pending key). */
	public function skip():Void {
		if (takeKey() != null)
			return;
		takeValue();
	}
}
