/*
 * The reader and writer are derived from the Haxe standard library's JsonParser and JsonPrinter, Copyright (C)2005-2019
 * Haxe Foundation, under the MIT license; see stdlib/LICENSE.
 */
package compiler.core;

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

/** Reads JSON text into `Dynamic` values. */
@:noWarning("throw-non-exception")
private class Parser {
	final text:String;
	#if wasm
	// Wasm strings are UTF-8: charCodeAt walks from the beginning to find a character.
	// Scan bytes once instead; JSON structural characters are all ASCII.
	final bytes:std.bytes.Bytes;
	#end
	final inputLength:Int;
	var position:Int = 0;

	public function new(text:String) {
		this.text = text;
		#if wasm
		bytes = std.bytes.Bytes.ofString(text);
		inputLength = bytes.length;
		#else
		inputLength = text.length;
		#end
	}

	inline function codeAt(offset:Int):Int {
		#if wasm
		return bytes.get(offset);
		#else
		return text.charCodeAt(offset);
		#end
	}

	inline function slice(offset:Int, length:Int):String {
		#if wasm
		return bytes.getString(offset, length);
		#else
		return text.substr(offset, length);
		#end
	}

	public function parseDocument():Dynamic {
		var result = parseValue();
		skipWhitespace();
		if (position != inputLength) throw invalid("trailing data");
		return result;
	}

	function parseValue():Dynamic {
		skipWhitespace();
		if (position >= inputLength) throw invalid("unexpected end of input");
		var code = codeAt(position);
		if (code == 34) return parseString();
		if (code == 123) return parseObject();
		if (code == 91) return parseArray();
		if (code == 116) return literal("true", true);
		if (code == 102) return literal("false", false);
		if (code == 110) return literal("null", null);
		if (code == 45 || code >= 48 && code <= 57) return parseNumber();
		throw invalid("unexpected character");
	}

	function parseObject():Dynamic {
		position++;
		var result:Dynamic = jsonDynamicObject();
		skipWhitespace();
		if (take(125)) return result;
		while (true) {
			skipWhitespace();
			if (position >= inputLength || codeAt(position) != 34) throw invalid("expected object field");
			var name:String = parseString();
			skipWhitespace();
			if (!take(58)) throw invalid("expected colon");
			Reflect.setField(result, name, parseValue());
			skipWhitespace();
			if (take(125)) return result;
			if (!take(44)) throw invalid("expected comma");
		}
	}

	function parseArray():Array<Dynamic> {
		position++;
		var result:Array<Dynamic> = [];
		skipWhitespace();
		if (take(93)) return result;
		while (true) {
			result.push(parseValue());
			skipWhitespace();
			if (take(93)) return result;
			if (!take(44)) throw invalid("expected comma");
		}
	}

	function parseString():String {
		position++;
		var output = new StringBuilder(), start = position;
		while (position < inputLength) {
			var code = codeAt(position++);
			if (code == 34) {
				output.append(slice(start, position - start - 1));
				return output.toString();
			}
			if (code < 32) throw invalid("control character in string");
			if (code != 92) continue;
			output.append(slice(start, position - start - 1));
			if (position >= inputLength) throw invalid("unfinished escape");
			var escaped = codeAt(position++);
			switch escaped {
				case 34, 47, 92: output.appendChar(escaped);
				case 98: output.appendChar(8);
				case 102: output.appendChar(12);
				case 110: output.appendChar(10);
				case 114: output.appendChar(13);
				case 116: output.appendChar(9);
				case 117:
					var high = hex4();
					if (high >= 0xd800 && high <= 0xdbff) {
						if (position + 2 > inputLength || codeAt(position) != 92 || codeAt(position + 1) != 117)
							throw invalid("unpaired high surrogate");
						position += 2;
						var low = hex4();
						if (low < 0xdc00 || low > 0xdfff) throw invalid("invalid low surrogate");
						output.appendChar(0x10000 + ((high - 0xd800) << 10) + low - 0xdc00);
					} else if (high >= 0xdc00 && high <= 0xdfff) throw invalid("unpaired low surrogate");
					else output.appendChar(high);
				default: throw invalid("invalid escape");
			}
			start = position;
		}
		throw invalid("unclosed string");
	}

	function parseNumber():Dynamic {
		var start = position;
		if (take(45) && position >= inputLength) throw invalid("unfinished number");
		if (take(48)) {
			if (position < inputLength && digit(codeAt(position))) throw invalid("leading zero");
		} else {
			if (position >= inputLength || !digit(codeAt(position))) throw invalid("expected digit");
			while (position < inputLength && digit(codeAt(position))) position++;
		}
		var floating = false;
		if (take(46)) {
			floating = true;
			if (position >= inputLength || !digit(codeAt(position))) throw invalid("expected fraction digit");
			while (position < inputLength && digit(codeAt(position))) position++;
		}
		if (position < inputLength && (codeAt(position) == 101 || codeAt(position) == 69)) {
			floating = true;
			position++;
			if (position < inputLength && (codeAt(position) == 43 || codeAt(position) == 45)) position++;
			if (position >= inputLength || !digit(codeAt(position))) throw invalid("expected exponent digit");
			while (position < inputLength && digit(codeAt(position))) position++;
		}
		var value = Std.parseFloat(slice(start, position - start));
		if (!floating && value >= -2147483648.0 && value <= 2147483647.0) {
			var whole = Math.trunc(value);
			if (whole == value)
				return whole;
		}
		return value;
	}

	function literal(name:String, value:Dynamic):Dynamic {
		if (slice(position, name.length) != name) throw invalid("invalid literal");
		position += name.length;
		return value;
	}

	function hex4():Int {
		if (position + 4 > inputLength) throw invalid("unfinished Unicode escape");
		var value = 0;
		for (_ in 0...4) {
			var code = codeAt(position++),
				digit = code >= 48 && code <= 57 ? code - 48
					: code >= 65 && code <= 70 ? code - 55 : code >= 97 && code <= 102 ? code - 87 : -1;
			if (digit < 0) throw invalid("invalid Unicode escape");
			value = value * 16 + digit;
		}
		return value;
	}

	function skipWhitespace():Void
		while (position < inputLength && whitespace(codeAt(position))) position++;

	function take(code:Int):Bool {
		if (position >= inputLength || codeAt(position) != code) return false;
		position++;
		return true;
	}

	/** The error for `message` at the current position, for the caller to throw. */
	function invalid(message:String):Exception
		return new Exception('$message at position $position');

	static function digit(code:Int):Bool return code >= 48 && code <= 57;
	static function whitespace(code:Int):Bool return code == 32 || code == 9 || code == 10 || code == 13;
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
