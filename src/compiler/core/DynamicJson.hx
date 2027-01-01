/*
 * The writer is derived from the Haxe standard library's JsonPrinter, Copyright (C)2005-2019
 * Haxe Foundation, under the MIT license; see stdlib/LICENSE.
 */
package compiler.core;

import runtime.DynamicAccess;
import runtime.ValueText;
import std.json.JsonReader;
import std.json.JsonToken;
import std.json.JsonValue;
import std.json.JsonWriter;

#if !wasm
internal inline function jsonDynamicObject():Dynamic
	return __reflect_dynamic_object();
#else
internal function jsonDynamicObject():Dynamic
	return new runtime.DynamicObject();
#end

/**
 * JSON for code that reads and writes untyped values: an object is an anonymous object, an
 * array an `Array<Dynamic>`, a number an `Int` when it is written as an integer that fits 32 bits and a `Float` otherwise.
 * A whole `Float` is written without a fraction (`1`, not `1.0`), and a number that is not finite as `null`: lockfiles,
 * fingerprints and protocol messages depend on these bytes, which `std.json.Json.print` does not give. Typed values are
 * `std.json.JsonValue`'s and `std.wire.JsonWire`'s.
 */
class DynamicJson {
	/** The value the JSON `text` holds. Throws when `text` is not JSON; of a repeated field name the last value wins. */
	public static function parse(text:String):Dynamic
		return new Parser(text).parseDocument();

	/**
	 * `value` as JSON text: on one line, or indented by `space` per level when given. Throws for a function and for a value
	 * that contains itself.
	 */
	public static function stringify(value:Dynamic, ?space:String):String {
		var out = JsonText.writer(space ?? "");
		write(out, value);
		return out.toString();
	}

	/** The untyped value `value` is, as `parse` gives it for the same JSON, for code that still reads untyped values. */
	public static function of(value:JsonValue):Dynamic
		switch value {
			case Null:
				return null;
			case Bool(flag):
				return flag;
			case Integer(whole):
				if (whole >= -2147483648 && whole <= 2147483647)
					return whole.toInt();
				return whole.toFloat();
			case Number(number):
				return number;
			case Text(text):
				return text;
			case List(items):
				var result:Array<Dynamic> = [for (item in items) of(item)];
				return result;
			case Object(fields):
				var object:Dynamic = jsonDynamicObject();
				for (field in fields)
					DynamicAccess.setField(object, field.name, of(field.value));
				return object;
		}

	/** The typed value of the untyped `value`, which `parse` or `of` made. */
	public static function valueOf(value:Dynamic):JsonValue
		return JsonValues.parse(stringify(value));

	/** Writes `value` as the next value of `out`, which `JsonText.writer` made: what is typed around it writes itself. */
	public static function write(out:JsonWriter, value:Dynamic):Void
		new Printer(out).write(value);
}

/** Builds `Dynamic` values from the tokens of a `JsonReader`. */
@:noWarning("throw-non-exception")
private class Parser {
	final reader:JsonReader;

	public function new(text:String) // Its callers' documents nest without a limit, as a compiler's syntax tree does, and may repeat a name.
		this.reader = new JsonReader(text, 0x7fffffff, true);

	public function parseDocument():Dynamic {
		var result = value(reader.next());
		var after = reader.next();
		if (!after.match(End))
			throw invalid(after);
		return result;
	}

	function value(token:JsonToken):Dynamic {
		switch token {
			case Null:
				return null;
			case Bool(scalar):
				return scalar;
			case Integer(scalar):
				if (scalar >= -2147483648 && scalar <= 2147483647)
					return scalar.toInt();
				return scalar.toFloat();
			case Number(scalar):
				return scalar;
			case Text(scalar):
				return scalar;
			case ListStart:
				var items:Array<Dynamic> = [];
				while (true) {
					var next = reader.next();
					if (next.match(ListEnd))
						return items;
					items.push(value(next));
				}
			case ObjectStart:
				var object:Dynamic = jsonDynamicObject();
				while (true)
					switch reader.next() {
						case ObjectEnd:
							return object;
						case Name(name):
							DynamicAccess.setField(object, name, value(reader.next()));
						case other:
							throw invalid(other);
					}
			case _:
				throw invalid(token);
		}
	}

	/** The error for `token` where it cannot be, for the caller to throw. */
	function invalid(token:JsonToken):Exception
		return new Exception('invalid JSON: ${token.match(Failed(_)) ? '$token' : "unexpected " + '$token'}');
}

/** Writes `Dynamic` values as JSON text. */
@:noWarning("throw-non-exception")
private class Printer {
	public final output:JsonWriter;
	/** The arrays and objects being written, by identity: a value met again inside itself is a cycle. */
	final active = new runtime.ObjectMap<Dynamic, Bool>();

	public function new(output:JsonWriter)
		this.output = output;

	public function write(value:Dynamic):Void {
		switch DynamicAccess.valueKind(value) {
			case 0:
				output.nil();
			case 1:
				output.string(cast(value, String));
			case 2:
				output.bool(cast(value, Bool));
			case 3:
				output.raw(ValueText.of(value));
			case 4:
				output.float(cast(value, Float));
			case 5:
				writeArray(value);
			case 6:
				throw new Exception("Cannot encode function as JSON");
			default:
				writeObject(value);
		}
	}

	function writeArray(value:Dynamic):Void {
		enter(value);
		output.beginArray();
		for (index in 0...DynamicAccess.arrayLength(value))
			write(DynamicAccess.arrayGet(value, index));
		output.endArray();
		active.remove(value);
	}

	function writeObject(value:Dynamic):Void {
		enter(value);
		output.beginObject();
		for (field in DynamicAccess.fields(value)) {
			output.name(field);
			write(DynamicAccess.field(value, field));
		}
		output.endObject();
		active.remove(value);
	}

	function enter(value:Dynamic):Void {
		if (active.exists(value))
			throw new Exception("Cyclic value cannot be encoded as JSON");
		active.set(value, true);
	}
}
