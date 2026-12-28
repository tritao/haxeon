package portable.toml;

#if haxeon
import std.toml.Toml;
import std.toml.TomlField;
import std.toml.TomlTable;
import std.toml.TomlValue;
#end

/**
 * Writes the values `TomlParser` reads (and `haxe.Json.parse` gives) as a TOML document. The top-level object's objects become
 * `[section]`s, an object in a section that holds further objects a `[section.name]`, and a non-empty array of tables
 * `[[section]]` (or `[[section.name]]`); any other object is an inline table, so `{"dependencies": {"a": {"path": "../a"}}}`
 * prints as `[dependencies]` then `a = { path = "../a" }`.
 *
 * Keys print in `order` where they are listed there (at any depth), then the rest alphabetically, so the output does not depend on
 * the runtime's field order. TOML has no null: a null field is left out, and a null in an array is an error. An integral float of more
 * than 32 bits prints as an integer, as `TomlParser` reads such integers into floats; a runtime that cannot tell `1.0` from `1`
 * (stock HashLink) prints both as `1`.
 *
 * Under Haxeon `std.toml` writes the keys and values; which tables become sections and in which order is decided here.
 */
class TomlPrinter {
	/**
	 * The TOML document of the table `value`, its keys in `order` first. Throws when `value` is not a table or holds
	 * what TOML cannot write.
	 */
	public static function print(value:Dynamic, ?order:Array<String>):String {
		if (!isTable(value))
			throw new haxe.Exception("a TOML document is a table");
		var printer = new TomlPrinter(order == null ? [] : order);
		printer.table(value, [], true);
		return printer.output.toString();
	}

	final order:Array<String>;
	final output = new StringBuf();

	function new(order:Array<String>)
		this.order = order;

	/** The keys of `value` that print as `key = value` lines, then the sections under `path`. */
	function table(value:Dynamic, path:Array<String>, root:Bool):Void {
		var names = sortedFields(value), sections:Array<{name:String, array:Bool}> = [];
		for (name in names) {
			var field:Dynamic = Reflect.field(value, name);
			if (field == null)
				continue;
			if (isTable(field) && (root || holdsTable(field)))
				sections.push({name: name, array: false});
			else if (isTableArray(field))
				sections.push({name: name, array: true});
			else {
				output.add(key(name));
				output.add(" = ");
				if (isArrayOfArrays(field))
					writeMultilineArray(cast field);
				else
					write(field);
				output.add("\n");
			}
		}
		for (section in sections) {
			var sectionPath = path.concat([section.name]),
				header = [for (part in sectionPath) key(part)].join(".");
			if (section.array) {
				var items:Array<Dynamic> = cast Reflect.field(value, section.name);
				for (item in items) {
					if (output.length > 0)
						output.add("\n");
					output.add("[[" + header + "]]\n");
					table(item, sectionPath, false);
				}
			} else {
				if (output.length > 0)
					output.add("\n");
				output.add("[" + header + "]\n");
				table(Reflect.field(value, section.name), sectionPath, false);
			}
		}
	}

	function writeMultilineArray(items:Array<Dynamic>):Void {
		output.add("[\n");
		for (item in items) {
			if (item == null)
				throw new haxe.Exception("TOML has no null: an array holds one");
			output.add("  ");
			write(item);
			output.add(",\n");
		}
		output.add("]");
	}

	#if haxeon
	function write(value:Dynamic):Void
		output.add(typed(value).toString());

	/** `value` as `std.toml` holds it. */
	function typed(value:Dynamic):TomlValue {
		if (value is String)
			return String(value);
		if (value is Bool)
			return Bool(value);
		if (value is TomlDateTime)
			return DateTime(value);
		if (value is Int)
			return Integer((value:Int));
		if (value is Float) {
			var number:Float = value;
			// An integer `TomlParser` read into a float, as it does not fit in 32 bits.
			return Math.ffloor(number) == number && Math.abs(number) <= 9007199254740992.0
				&& Math.abs(number) > 2147483647.0 ? Integer(number.toInt64()) : Float(number);
		}
		if (value is Array) {
			var items:Array<Dynamic> = cast value;
			return Array([
				for (item in items)
					item == null ? throw new haxe.Exception("TOML has no null: an array holds one") : typed(item)
			]);
		}
		if (isTable(value))
			return Table(TomlTable.of([
				for (name in sortedFields(value))
					if (Reflect.field(value, name) != null)
					new TomlField(name, typed(Reflect.field(value, name)))
			]));
		throw new haxe.Exception('cannot write ${Std.string(value)} as TOML');
	}

	static function key(name:String):String
		return Toml.stringifyKey(name);
	#else
	function write(value:Dynamic):Void {
		if (value is String)
			string(value);
		else if (value is Bool)
			output.add(value ? "true" : "false");
		else if (value is TomlDateTime)
			output.add((value:TomlDateTime).text);
		else if ((value is Int) || (value is Float))
			output.add(number(value));
		else if (value is Array) {
			var items:Array<Dynamic> = cast value;
			output.add("[");
			for (index in 0...items.length) {
				if (items[index] == null)
					throw new haxe.Exception("TOML has no null: an array holds one");
				if (index > 0)
					output.add(", ");
				write(items[index]);
			}
			output.add("]");
		} else if (isTable(value)) {
			var first = true;
			output.add("{");
			for (name in sortedFields(value)) {
				var field:Dynamic = Reflect.field(value, name);
				if (field == null)
					continue;
				output.add(first ? " " : ", ");
				first = false;
				output.add(key(name));
				output.add(" = ");
				write(field);
			}
			output.add(first ? "}" : " }");
		} else
			throw new haxe.Exception('cannot write ${Std.string(value)} as TOML');
	}

	static function number(value:Dynamic):String {
		if (Math.isNaN(value))
			return "nan";
		if (!Math.isFinite(value))
			return value > 0 ? "inf" : "-inf";
		if (Math.ffloor(value) == value && Math.abs(value) <= 9007199254740992.0
			&& ((value is Int) || Math.abs(value) > 2147483647.0))
			return (value < 0 ? "-" : "") + integerDigits(Math.abs(value));
		var text = Std.string(value);
		return text.indexOf(".") >= 0 || text.indexOf("e") >= 0 || text.indexOf("E") >= 0 ? text : text + ".0";
	}

	static function integerDigits(value:Float):String {
		var digits = "";
		while (value >= 1) {
			var rest = Math.ffloor(value / 10);
			digits = Std.string(Std.int(value - rest * 10)) + digits;
			value = rest;
		}
		return digits == "" ? "0" : digits;
	}

	function string(value:String):Void {
		output.add("\"");
		var run = 0;
		for (index in 0...value.length) {
			var code = value.charCodeAt(index), escaped = switch code {
				case "\"".code: "\\\"";
				case "\\".code: "\\\\";
				case "\n".code: "\\n";
				case "\r".code: "\\r";
				case "\t".code: "\\t";
				case 8: "\\b";
				case 12: "\\f";
				case _ if (code < 0x20 || code == 0x7F): "\\u00" + StringTools.hex(code, 2);
				case _: null;
			}
			if (escaped != null) {
				output.add(value.substring(run, index));
				output.add(escaped);
				run = index + 1;
			}
		}
		output.add(value.substring(run, value.length));
		output.add("\"");
	}

	static function key(name:String):String {
		if (name.length == 0)
			return "\"\"";
		for (index in 0...name.length) {
			var code = name.charCodeAt(index);
			if (!(code >= "a".code && code <= "z".code || code >= "A".code && code <= "Z".code
				|| code >= "0".code && code <= "9".code || code == "_".code || code == "-".code)) {
				var printer = new TomlPrinter([]);
				printer.string(name);
				return printer.output.toString();
			}
		}
		return name;
	}
	#end

	function sortedFields(value:Dynamic):Array<String> {
		var names = Reflect.fields(value);
		names.sort((left, right) -> {
			var leftRank = order.indexOf(left), rightRank = order.indexOf(right);
			if (leftRank >= 0 || rightRank >= 0)
				return leftRank < 0 ? 1 : rightRank < 0 ? -1 : leftRank - rightRank;
			return left < right ? -1 : left > right ? 1 : 0;
		});
		return names;
	}

	static function holdsTable(value:Dynamic):Bool {
		for (name in Reflect.fields(value))
			if (isTable(Reflect.field(value, name)))
				return true;
		return false;
	}

	static function isTable(value:Dynamic):Bool
		return value != null && Reflect.isObject(value) && !(value is String) && !(value is Array)
			&& !(value is TomlDateTime);

	static function isTableArray(value:Dynamic):Bool {
		if (!(value is Array))
			return false;
		var items:Array<Dynamic> = cast value;
		if (items.length == 0)
			return false;
		for (item in items)
			if (!isTable(item))
				return false;
		return true;
	}

	static function isArrayOfArrays(value:Dynamic):Bool {
		if (!(value is Array))
			return false;
		var items:Array<Dynamic> = cast value;
		if (items.length == 0)
			return false;
		for (item in items)
			if (!(item is Array))
				return false;
		return true;
	}
}
