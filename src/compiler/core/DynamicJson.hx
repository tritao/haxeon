/*
 * The writer is derived from the Haxe standard library's JsonPrinter, Copyright (C)2005-2019
 * Haxe Foundation, under the MIT license; see stdlib/LICENSE.
 */
package compiler.core;

import std.json.JsonReader;
import std.json.JsonToken;
import std.text.StringBuilder;

#if !wasm
internal inline function jsonDynamicObject():Dynamic
	return __reflect_dynamic_object();
#else
internal function jsonDynamicObject():Dynamic
	return new runtime.DynamicObject();
#end

#if !wasm
@:hlNative("haxeon_runtime", "__json_value_kind")
internal extern function jsonValueKind(value:Dynamic):Int;

@:hlNative("haxeon_runtime", "__reflect_array_get")
internal extern function jsonArrayGet(value:Dynamic, index:Int):Dynamic;

@:hlNative("haxeon_runtime", "__reflect_array_length")
internal extern function jsonArrayLength(value:Dynamic):Int;
#else
internal function jsonValueKind(value:Dynamic):Int {
	if (value == null) return 0;
	if (value is String) return 1;
	if (value is Bool) return 2;
	if (value is Int) return 3;
	if (value is Float) return 4;
	if (value is Array) return 5;
	return 7;
}

internal function jsonArrayGet(value:Dynamic, index:Int):Dynamic
	return (cast(value, Array<Dynamic>))[index];
#end

/**
 * JSON for code that reads and writes untyped values, as `TomlDocument` does for TOML: an object is an anonymous object, an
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
		var printer = new Printer(space);
		printer.write(value);
		return printer.output.toString();
	}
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
							Reflect.setField(object, name, value(reader.next()));
						case other:
							throw invalid(other);
					}
			case _:
				throw invalid(token);
		}
	}

	/** The error for `token` where it cannot be, for the caller to throw. */
	function invalid(token:JsonToken):Exception
		return new Exception('invalid JSON: ${token.match(Failed(_)) ? Std.string(token) : "unexpected " + Std.string(token)}');
}

/** Writes `Dynamic` values as JSON text. */
@:noWarning("throw-non-exception")
private class Printer {
	public final output = new StringBuilder();
	/** The arrays and objects being written, by identity: a value met again inside itself is a cycle. */
	final active = new runtime.ObjectMap<Dynamic, Bool>();
	final indent:String;
	var depth:Int = 0;

	public function new(space:Null<String>)
		this.indent = space == null ? "" : space;

	public function write(value:Dynamic):Void {
		switch jsonValueKind(value) {
			case 0:
				output.append("null");
			case 1:
				output.appendJson(cast(value, String), true);
			case 2:
				output.append(cast(value, Bool) ? "true" : "false");
			case 3:
				output.append(Std.string(value));
			case 4:
				var number = cast(value, Float);
				#if wasm
				output.append(number == number && number != 1.0 / 0.0
					&& number != -1.0 / 0.0 ? Std.string(number) : "null");
				#else
				output.append(Math.isFinite(number) ? Std.string(number) : "null");
				#end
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
		output.append("[");
		depth++;
		#if wasm
		var length = cast(value, Array<Dynamic>).length;
		#else
		var length = jsonArrayLength(value);
		#end
		for (index in 0...length) {
			if (index > 0)
				output.append(",");
			line();
			write(jsonArrayGet(value, index));
		}
		depth--;
		if (length > 0)
			line();
		output.append("]");
		active.remove(value);
	}

	function writeObject(value:Dynamic):Void {
		enter(value);
		var fields = Reflect.fields(value);
		output.append("{");
		depth++;
		for (index in 0...fields.length) {
			if (index > 0)
				output.append(",");
			line();
			var field = fields[index];
			output.appendJson(field, true);
			output.append(indent.length == 0 ? ":" : ": ");
			write(Reflect.field(value, field));
		}
		depth--;
		if (fields.length > 0)
			line();
		output.append("}");
		active.remove(value);
	}

	function enter(value:Dynamic):Void {
		if (active.exists(value))
			throw new Exception("Cyclic value cannot be encoded as JSON");
		active.set(value, true);
	}

	function line():Void {
		if (indent.length == 0)
			return;
		output.append("\n");
		for (_ in 0...depth)
			output.append(indent);
	}
}
