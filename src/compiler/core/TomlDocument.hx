package compiler.core;

import compiler.core.DynamicJson;
import runtime.DynamicAccess;
import std.text.StringBuilder;
import std.toml.Toml;
import std.toml.TomlDateTime;
import std.toml.TomlField;
import std.toml.TomlTable;
import std.toml.TomlValue;

/**
 * TOML documents as the values `DynamicJson.parse` gives for JSON, so code that reads a manifest in either format reads one shape: a
 * table is an anonymous object, an array an `Array<Dynamic>`, a string a `String`, a boolean a `Bool` and a float a `Float`. An
 * integer is an `Int`, or a `Float` when it does not fit in 32 bits (exact up to 2^53). A date or time is a `TomlDateTime`.
 * `std.toml` reads and writes the TOML.
 */
class TomlDocument {
	/** The table the TOML document `text` holds. Throws a `TomlDocumentError` when it is not valid TOML 1.0. */
	public static function parse(text:String):Dynamic
		return switch Toml.parse(text) {
			case Ok(document): object(document);
			case Err(error): throw new TomlDocumentError(error.message, error.line, error.column);
		}

	/**
	 * The TOML document of the table `value`, its keys in `order` first (`TomlDocumentPrinter`). Throws when `value` is not a
	 * table or holds what TOML cannot write.
	 */
	public static function print(value:Dynamic, ?order:Array<String>):String
		return TomlDocumentPrinter.print(value, order);

	static function object(table:TomlTable):Dynamic {
		var result:Dynamic = {};
		for (field in table)
			DynamicAccess.setField(result, field.name, plain(field.value));
		return result;
	}

	static function plain(value:TomlValue):Dynamic
		return switch value {
			case String(text): text;
			case Integer(whole): whole >= -2147483648 && whole <= 2147483647 ? whole.toInt() : whole.toFloat();
			case Float(number): number;
			case Bool(flag): flag;
			case DateTime(date): date;
			case Array(items):
				var result:Array<Dynamic> = [for (item in items) plain(item)];
				result;
			case Table(fields): object(fields);
		}
}

/** A TOML document that is not valid, with where: `line` and `column` count from 1, the column in characters. */
class TomlDocumentError extends Exception {
	public final line:Int;
	public final column:Int;

	/** What is wrong, without the position. */
	public final reason:String;

	/** The error `reason` at `line` and `column`, whose message gives both. */
	public function new(reason:String, line:Int, column:Int) {
		super('line $line, column $column: $reason');
		this.reason = reason;
		this.line = line;
		this.column = column;
	}
}

/**
 * Writes the values `TomlDocument` reads (and `DynamicJson.parse` gives) as a TOML document. The top-level object's objects become
 * `[section]`s, an object in a section that holds further objects a `[section.name]`, and a non-empty array of tables
 * `[[section]]` (or `[[section.name]]`); any other object is an inline table, so `{"dependencies": {"a": {"path": "../a"}}}`
 * prints as `[dependencies]` then `a = { path = "../a" }`.
 *
 * Keys print in `order` where they are listed there (at any depth), then the rest alphabetically, so the output does not depend on
 * the runtime's field order. TOML has no null: a null field is left out, and a null in an array is an error. An integral float of
 * more than 32 bits prints as an integer, as `TomlDocument` reads such integers into floats.
 *
 * `std.toml` writes the keys and values; which tables become sections and in which order is decided here.
 */
private class TomlDocumentPrinter {
	public static function print(value:Dynamic, ?order:Array<String>):String {
		if (!isTable(value))
			throw new Exception("a TOML document is a table");
		var printer = new TomlDocumentPrinter(order == null ? [] : order);
		printer.table(value, [], true);
		return printer.output.toString();
	}

	final order:Array<String>;
	final output = new StringBuilder();

	function new(order:Array<String>)
		this.order = order;

	/** The keys of `value` that print as `key = value` lines, then the sections under `path`. */
	function table(value:Dynamic, path:Array<String>, root:Bool):Void {
		var names = sortedFields(value), sections:Array<{name:String, array:Bool}> = [];
		for (name in names) {
			var field:Dynamic = DynamicAccess.field(value, name);
			if (field == null)
				continue;
			if (isTable(field) && (root || holdsTable(field)))
				sections.push({name: name, array: false});
			else if (isTableArray(field))
				sections.push({name: name, array: true});
			else {
				output.append(key(name));
				output.append(" = ");
				if (isArrayOfArrays(field))
					writeMultilineArray(cast field);
				else
					write(field);
				output.append("\n");
			}
		}
		for (section in sections) {
			var sectionPath = path.concat([section.name]),
				header = [for (part in sectionPath) key(part)].join(".");
			if (section.array) {
				var items:Array<Dynamic> = cast DynamicAccess.field(value, section.name);
				for (item in items) {
					if (output.byteLength() > 0)
						output.append("\n");
					output.append("[[" + header + "]]\n");
					table(item, sectionPath, false);
				}
			} else {
				if (output.byteLength() > 0)
					output.append("\n");
				output.append("[" + header + "]\n");
				table(DynamicAccess.field(value, section.name), sectionPath, false);
			}
		}
	}

	function writeMultilineArray(items:Array<Dynamic>):Void {
		output.append("[\n");
		for (item in items) {
			if (item == null)
				throw new Exception("TOML has no null: an array holds one");
			output.append("  ");
			write(item);
			output.append(",\n");
		}
		output.append("]");
	}

	function write(value:Dynamic):Void
		output.append(typed(value).toString());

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
			// An integer `TomlDocument` read into a float, as it does not fit in 32 bits.
			return Math.ffloor(number) == number && Math.abs(number) <= 9007199254740992.0
				&& Math.abs(number) > 2147483647.0 ? Integer(number.toInt64()) : Float(number);
		}
		if (value is Array) {
			var items:Array<Dynamic> = cast value;
			return Array([
				for (item in items)
					item == null ? throw new Exception("TOML has no null: an array holds one") : typed(item)
			]);
		}
		if (isTable(value))
			return Table(TomlTable.of([
				for (name in sortedFields(value))
					if (DynamicAccess.field(value, name) != null)
					new TomlField(name, typed(DynamicAccess.field(value, name)))
			]));
		throw new Exception('cannot write ${value} as TOML');
	}

	static function key(name:String):String
		return Toml.stringifyKey(name);

	function sortedFields(value:Dynamic):Array<String> {
		var names = DynamicAccess.fields(value);
		names.sort((left, right) -> {
			var leftRank = order.indexOf(left), rightRank = order.indexOf(right);
			if (leftRank >= 0 || rightRank >= 0)
				return leftRank < 0 ? 1 : rightRank < 0 ? -1 : leftRank - rightRank;
			return left < right ? -1 : left > right ? 1 : 0;
		});
		return names;
	}

	static function holdsTable(value:Dynamic):Bool {
		for (name in DynamicAccess.fields(value))
			if (isTable(DynamicAccess.field(value, name)))
				return true;
		return false;
	}

	static function isTable(value:Dynamic):Bool
		return value != null && DynamicAccess.isObject(value) && !(value is String) && !(value is Array)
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
