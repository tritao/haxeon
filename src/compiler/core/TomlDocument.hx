package compiler.core;

import std.json.JsonField;
import std.json.JsonObject;
import std.json.JsonValue;
import std.text.StringBuilder;
import std.toml.Toml;
import std.toml.TomlDateTime;
import std.toml.TomlField;
import std.toml.TomlTable;
import std.toml.TomlValue;

/**
 * TOML documents as the `JsonValue`s `JsonValues.parse` gives for JSON, so code that reads a manifest in either format reads one
 * shape. An integer is an `Integer` and a float a `Number`; a date or time, which JSON has no value for, is what
 * `JsonValues.dateTime` makes. `std.toml` reads and writes the TOML.
 */
class TomlDocument {
	/** The table the TOML document `text` holds. Throws a `TomlDocumentError` when it is not valid TOML 1.0. */
	public static function parse(text:String):JsonValue
		return switch Toml.parse(text) {
			case Ok(document): object(document);
			case Err(error): throw new TomlDocumentError(error.message, error.line, error.column);
		}

	/**
	 * The TOML document of the table `value`, its keys in `order` first (`TomlDocumentPrinter`). Throws when `value` is not a
	 * table or holds what TOML cannot write.
	 */
	public static function print(value:JsonValue, ?order:Array<String>):String
		return TomlDocumentPrinter.print(value, order);

	static function object(table:TomlTable):JsonValue
		return JsonValue.Object(JsonObject.of([for (field in table) new JsonField(field.name, plain(field.value))]));

	static function plain(value:TomlValue):JsonValue
		return switch value {
			case String(text): JsonValue.Text(text);
			case Integer(whole): JsonValue.Integer(whole);
			case Float(number): JsonValue.Number(number);
			case Bool(flag): JsonValue.Bool(flag);
			case DateTime(date): JsonValues.dateTime(date.text);
			case Array(items): JsonValue.List([for (item in items) plain(item)]);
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
 * Writes the values `TomlDocument` reads (and `JsonValues.parse` gives) as a TOML document. The top-level object's objects become
 * `[section]`s, an object in a section that holds further objects a `[section.name]`, and a non-empty array of tables
 * `[[section]]` (or `[[section.name]]`); any other object is an inline table, so `{"dependencies": {"a": {"path": "../a"}}}`
 * prints as `[dependencies]` then `a = { path = "../a" }`.
 *
 * Keys print in `order` where they are listed there (at any depth), then the rest alphabetically, so the output does not depend on
 * the order the fields have. TOML has no null: a null field is left out, and a null in an array is an error. An integral float of
 * more than 32 bits prints as an integer, as a document may write a large whole number with an exponent.
 *
 * `std.toml` writes the keys and values; which tables become sections and in which order is decided here.
 */
private class TomlDocumentPrinter {
	public static function print(value:JsonValue, ?order:Array<String>):String {
		var root = JsonValues.table(value);
		if (root == null)
			throw new Exception("a TOML document is a table");
		var printer = new TomlDocumentPrinter(order == null ? [] : order);
		printer.table(root, [], true);
		return printer.output.toString();
	}

	final order:Array<String>;
	final output = new StringBuilder();

	function new(order:Array<String>)
		this.order = order;

	/** The keys of `value` that print as `key = value` lines, then the sections under `path`. */
	function table(value:JsonObject, path:Array<String>, root:Bool):Void {
		var sections:Array<{name:String, tables:Array<JsonObject>, array:Bool}> = [];
		for (name in sortedFields(value)) {
			var field = JsonValues.get(value, name);
			if (field == null)
				continue;
			var nested = JsonValues.table(field), items = tableArray(field);
			if (nested != null && (root || holdsTable(nested)))
				sections.push({name: name, tables: [nested], array: false});
			else if (items != null)
				sections.push({name: name, tables: items, array: true});
			else {
				output.append(key(name));
				output.append(" = ");
				var rows = arrayOfArrays(field);
				if (rows != null)
					writeMultilineArray(rows);
				else
					write(field);
				output.append("\n");
			}
		}
		for (section in sections) {
			var sectionPath = path.concat([section.name]),
				header = [for (part in sectionPath) key(part)].join(".");
			for (item in section.tables) {
				if (output.byteLength() > 0)
					output.append("\n");
				output.append(section.array ? "[[" + header + "]]\n" : "[" + header + "]\n");
				table(item, sectionPath, false);
			}
		}
	}

	function writeMultilineArray(items:Array<JsonValue>):Void {
		output.append("[\n");
		for (item in items) {
			output.append("  ");
			write(item);
			output.append(",\n");
		}
		output.append("]");
	}

	function write(value:JsonValue):Void
		output.append(typed(value).toString());

	/** `value` as `std.toml` holds it. */
	function typed(value:JsonValue):TomlValue {
		var date = JsonValues.dateTimeText(value);
		if (date != null)
			return TomlValue.DateTime(TomlDateTime.parse(date).unwrap());
		return switch value {
			case Null: throw new Exception("TOML has no null: an array holds one");
			case Bool(flag): TomlValue.Bool(flag);
			case Integer(whole): TomlValue.Integer(whole);
			case Number(number): Math.ffloor(number) == number && Math.abs(number) <= 9007199254740992.0
				&& Math.abs(number) > 2147483647.0 ? TomlValue.Integer(number.toInt64()) : TomlValue.Float(number);
			case Text(text): TomlValue.String(text);
			case List(items): TomlValue.Array([for (item in items) typed(item)]);
			case Object(fields): TomlValue.Table(TomlTable.of([for (name in sortedFields(fields)) {
					var field = JsonValues.get(fields, name);
					if (field != null)
						new TomlField(name, typed(field));
				}]));
		}
	}

	static function key(name:String):String
		return Toml.stringifyKey(name);

	function sortedFields(value:JsonObject):Array<String> {
		var names = [for (field in value) field.name];
		names.sort((left, right) -> {
			var leftRank = order.indexOf(left), rightRank = order.indexOf(right);
			if (leftRank >= 0 || rightRank >= 0)
				return leftRank < 0 ? 1 : rightRank < 0 ? -1 : leftRank - rightRank;
			return left < right ? -1 : left > right ? 1 : 0;
		});
		return names;
	}

	static function holdsTable(value:JsonObject):Bool {
		for (field in value)
			if (JsonValues.table(field.value) != null)
				return true;
		return false;
	}

	/** The tables of `value` when it is a non-empty array of nothing else. */
	static function tableArray(value:JsonValue):Null<Array<JsonObject>> {
		var items = value.asList();
		if (items == null || items.length == 0)
			return null;
		var tables:Array<JsonObject> = [];
		for (item in items) {
			var entry = JsonValues.table(item);
			if (entry == null)
				return null;
			tables.push(entry);
		}
		return tables;
	}

	/** The items of `value` when it is a non-empty array of arrays. */
	static function arrayOfArrays(value:JsonValue):Null<Array<JsonValue>> {
		var items = value.asList();
		if (items == null || items.length == 0)
			return null;
		for (item in items)
			if (item.asList() == null)
				return null;
		return items;
	}
}
