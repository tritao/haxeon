/* Derived from the Haxe standard library JsonPrinter under the MIT license. */

package haxe.format;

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

	final output = new StringBuf();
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
				output.add("null");
			case 1:
				quote(cast(value, String));
			case 2:
				output.add(cast(value, Bool) ? "true" : "false");
			case 3:
				output.add(Std.string(value));
			case 4:
				var number = cast(value, Float);
				#if wasm
				output.add(number == number && number != 1.0 / 0.0
					&& number != -1.0 / 0.0 ? Std.string(number) : "null");
				#else
				output.add(Math.isFinite(number) ? Std.string(number) : "null");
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
		output.add("[");
		depth++;
		#if wasm
		var length = cast(value, Array<Dynamic>).length;
		#else
		var length = jsonArrayLength(value);
		#end
		for (index in 0...length) {
			if (index > 0)
				output.add(",");
			line();
			write(index, jsonArrayGet(value, index));
		}
		depth--;
		if (length > 0)
			line();
		output.add("]");
		active.remove(value);
	}

	function writeObject(value:Dynamic):Void {
		enter(value);
		var fields = Reflect.fields(value);
		output.add("{");
		depth++;
		for (index in 0...fields.length) {
			if (index > 0)
				output.add(",");
			line();
			var field = fields[index];
			quote(field);
			output.add(indent.length == 0 ? ":" : ": ");
			write(field, Reflect.field(value, field));
		}
		depth--;
		if (fields.length > 0)
			line();
		output.add("}");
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
		output.add("\n");
		for (_ in 0...depth)
			output.add(indent);
	}

	function quote(value:String):Void {
		output.add('"');
		var start = 0;
		for (index in 0...value.length) {
			var code = value.charCodeAt(index),
				escaped:Null<String> = switch code {
					case 34: '\\"';
					case 92: '\\\\';
					case 8: '\\b';
					case 9: '\\t';
					case 10: '\\n';
					case 12: '\\f';
					case 13: '\\r';
					default: code < 32 ? '\\u00' + StringTools.hex(code, 2) : null;
				};
			if (escaped == null)
				continue;
			output.addSub(value, start, index - start);
			output.add(escaped);
			start = index + 1;
		}
		output.addSub(value, start, value.length - start);
		output.add('"');
	}
}
