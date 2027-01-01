package project;

import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import std.json.JsonObject;
import std.json.JsonValue;

/** Checks shared by the parsers of manifests, lockfiles and registry indexes. */
class ManifestSchema {
	/**
	 * The format version `raw` gives, which must be the integer `expected`. A fraction (`1.5`), a string (`"1"`) or a missing
	 * version is an error, where `Std.int` would have taken `1.5` and `"1"` for 1.
	 */
	public static function requireVersion(raw:Null<JsonValue>, expected:Int, path:String):Int {
		var number = raw == null ? null : raw.asNumber(),
			numeric:Float = number == null ? Math.NaN : number;
		if (Math.isNaN(numeric) || Math.ffloor(numeric) != numeric || numeric.toInt() != expected)
			throw new InternalError('$path has an unsupported version "${JsonValues.display(raw)}" (the format is version $expected)');
		return expected;
	}

	/** Rejects a `value` that is not a single file name: empty, `.`, `..`, or with a path separator. */
	public static function validatePathSegment(value:Null<String>, label:String):Void {
		if (value == null || value.isEmpty() || value == "." || value == ".." || value.contains("/")
			|| value.contains("\\"))
			throw new InternalError('Invalid $label "$value"');
	}

	/**
	 * Whether a JSON value and a TOML value represent the same data: a JSON null field, which TOML cannot write, means what a
	 * missing key means. Numbers compare by value, as TOML may write a whole float as an integer.
	 */
	public static function sameValue(json:JsonValue, toml:JsonValue):Bool
		return switch json {
			case Null: toml.match(Null);
			case Bool(flag): toml.asBool() == flag;
			case Integer(whole): toml.asInteger() != null
				? toml.asInteger() == whole : toml.asNumber() == whole.toFloat();
			case Number(number): toml.asNumber() == number;
			case Text(text): toml.asText() == text;
			case List(items):
				var others = toml.asList();
				if (others == null || others.length != items.length)
					false;
				else {
					var same = true;
					for (index in 0...items.length)
						if (same && !sameValue(items[index], others[index]))
							same = false;
					same;
				}
			case Object(fields):
				var other = toml.asObject();
				other != null && sameFields(fields, other);
		}

	static function sameFields(json:JsonObject, toml:JsonObject):Bool {
		var written = 0;
		for (field in json) {
			if (field.value.match(Null))
				continue;
			written++;
			var other = toml.field(field.name);
			if (other == null || !sameValue(field.value, other))
				return false;
		}
		return written == toml.length;
	}
}

/**
 * A JSON or TOML table checked to be one (`JsonValues.table`), read by typed field accessors. `context` names the table in
 * errors: an error reads `$context requires a non-empty "name" string`.
 *
 * A field counts as left out when it is missing or null, except for `has`, which says whether the table names it at all.
 */
class ManifestObject {
	/** The table's fields. */
	public final fields:JsonObject;

	/** What errors call this table: the file's path, or the path and the table's place in it. */
	public final context:String;

	public function new(fields:JsonObject, context:String) {
		this.fields = fields;
		this.context = context;
	}

	/** The JSON object `content` holds; `kind` names the file in a parse error (`registry index`). */
	public static function parseJson(content:String, path:String, ?kind:String):ManifestObject {
		var parsed:JsonValue;
		try {
			parsed = JsonValues.parse(content);
		} catch (error:Exception) {
			throw new InternalError('Could not parse ${kind == null ? "" : kind + " "}$path: ${error}');
		}
		return of(parsed, path);
	}

	/** `raw` as a table named `path` in errors; `label` names the field it came from when it is not one. */
	public static function of(raw:Null<JsonValue>, path:String, ?label:String):ManifestObject {
		var table = JsonValues.table(raw);
		if (table == null)
			throw new InternalError(label == null
				? '$path must contain a JSON object' : '$path "$label" must be an object');
		return new ManifestObject(table, path);
	}

	/** `raw` as a table named `context` in errors, or null when it is not a table (for a caller that reports that itself). */
	public static function tryOf(raw:Null<JsonValue>, context:String):Null<ManifestObject> {
		var table = JsonValues.table(raw);
		return table == null ? null : new ManifestObject(table, context);
	}

	/** The same table, named `context` in errors. */
	public function within(context:String):ManifestObject
		return new ManifestObject(fields, context);

	/** Whether the table names `field`, even as null. */
	public function has(field:String):Bool
		return fields.has(field);

	public function keys():Array<String>
		return [for (field in fields) field.name];

	/** `field`'s value unchecked, for a value of more than one shape; null when it is left out. */
	public function get(field:String):Null<JsonValue>
		return JsonValues.get(fields, field);

	public function requiredString(field:String):String
		return nonEmptyString(get(field), field);

	/** `field`, a non-empty string, or `fallback` when it is left out. */
	public function optionalString(field:String, fallback:String):String {
		var value = get(field);
		return value == null ? fallback : nonEmptyString(value, field);
	}

	/** `field`, a non-empty string, or null when it is left out. */
	public function optionalNullableString(field:String):Null<String> {
		var value = get(field);
		return value == null ? null : nonEmptyString(value, field);
	}

	/** `field`, any string (an empty one too), or null when it is left out. */
	public function nullableString(field:String):Null<String> {
		var value = get(field);
		if (value == null)
			return null;
		var text = value.asText();
		if (text == null)
			throw new InternalError('$context "$field" must be a string');
		return text;
	}

	public function optionalBool(field:String, fallback:Bool):Bool {
		var value = get(field);
		if (value == null)
			return fallback;
		var flag = value.asBool();
		if (flag == null)
			throw new InternalError('$context "$field" must be a boolean');
		return flag;
	}

	/** `field`, an integer: a fraction (`1.5`), a string (`"1"`) or a left-out field is an error. */
	public function requiredInt(field:String):Int {
		var whole = JsonText.intOf(get(field));
		if (whole == null)
			throw new InternalError('$context "$field" must be an integer');
		return whole;
	}

	/** `field`, any number, or null when it is left out; a caller that needs a whole number checks the fraction itself. */
	public function optionalNumber(field:String):Null<Float> {
		var value = get(field);
		if (value == null)
			return null;
		var number = value.asNumber();
		if (number == null)
			throw new InternalError('$context "$field" must be a number');
		return number;
	}

	/** `field`, an array of values of any shape, or null when it is left out. */
	public function optionalArray(field:String):Null<Array<JsonValue>> {
		var value = get(field);
		if (value == null)
			return null;
		var items = value.asList();
		if (items == null)
			throw new InternalError('$context "$field" must be an array');
		return items;
	}

	/** `field`, an array of non-empty strings, or a copy of `fallback` when it is left out. */
	public function stringArray(field:String, fallback:Array<String>):Array<String> {
		var value = get(field);
		if (value == null)
			return fallback.copy();
		var items = value.asList();
		if (items == null)
			throw new InternalError('$context "$field" must be an array of strings');
		var result:Array<String> = [];
		for (item in items) {
			var text = item.asText();
			if (text == null || text.isEmpty())
				throw new InternalError('$context "$field" must contain only non-empty strings');
			result.push(text);
		}
		return result;
	}

	/** The table at `field`, named like this one in errors, or null when it is left out; `label` names it when it is not a table. */
	public function optionalObject(field:String, ?label:String):Null<ManifestObject> {
		var value = get(field);
		if (value == null)
			return null;
		var table = JsonValues.table(value);
		if (table == null)
			throw new InternalError('$context "${label == null ? field : label}" must be an object');
		return new ManifestObject(table, context);
	}

	public function requiredObject(field:String, ?label:String):ManifestObject {
		var value = optionalObject(field, label);
		if (value == null)
			throw new InternalError('$context "${label == null ? field : label}" must be an object');
		return value;
	}

	/** The table's `version`, which must be `expected`; one left out is `optionalDefault`, or an error without one. */
	public function requireVersion(expected:Int, ?optionalDefault:Int):Int {
		var value = get("version");
		if (value == null && optionalDefault != null)
			return optionalDefault;
		return ManifestSchema.requireVersion(value, expected, context);
	}

	function nonEmptyString(value:Null<JsonValue>, field:String):String {
		var text = value == null ? null : value.asText();
		if (text == null || text.isEmpty())
			throw new InternalError('$context requires a non-empty "$field" string');
		return text;
	}
}
