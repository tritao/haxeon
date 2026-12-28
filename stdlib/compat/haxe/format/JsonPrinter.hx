/* Derived from the Haxe standard library JsonPrinter under the MIT license. */

package haxe.format;

import std.text.StringBuilder;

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

/** The JSON writer `haxe.Json.stringify` uses. */
@:noWarning("throw-non-exception")
class JsonPrinter {
	/** `value` as JSON text, as `haxe.Json.stringify` writes it. Throws for a value that contains itself. */
	public static function print(value:Dynamic, ?replacer:(key:Dynamic, value:Dynamic) -> Dynamic,
			?space:String):String {
		var printer = new JsonPrinter(replacer, space);
		printer.write("", value);
		return printer.output.toString();
	}

	final output = new StringBuilder();
	/** The arrays and objects being written, by identity: a value met again inside itself is a cycle. */
	final active = new haxe.ds.ObjectMap<Dynamic, Bool>();
	final replacer:Null<(key:Dynamic, value:Dynamic) -> Dynamic>;
	final indent:String;
	var depth:Int = 0;

	function new(replacer:Null<(key:Dynamic, value:Dynamic) -> Dynamic>, space:Null<String>) {
		this.replacer = replacer;
		this.indent = space == null ? "" : space;
	}

	function write(key:Dynamic, original:Dynamic):Void {
		var value = replacer == null ? original : replacer(key, original);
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
			write(index, jsonArrayGet(value, index));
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
			write(field, Reflect.field(value, field));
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
