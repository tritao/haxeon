package project;

import compiler.core.DynamicJson;
import compiler.core.InternalError;
import runtime.DynamicAccess;

/** Checks shared by the parsers of manifests, lockfiles and registry indexes. */
class ManifestSchema {
	/** Whether `value` is a table: `Reflect.isObject` is true of a string and an array too. */
	public static function isObject(value:Dynamic):Bool
		return value != null && DynamicAccess.isObject(value) && !(value is Array) && !(value is String);

	/**
	 * The format version `raw` gives, which must be the integer `expected`. A fraction (`1.5`), a string (`"1"`) or a missing
	 * version is an error, where `Std.int` would have taken `1.5` and `"1"` for 1.
	 */
	public static function requireVersion(raw:Dynamic, expected:Int, path:String):Int {
		var numeric:Float = if (raw is Int)(cast raw:Int) else if (raw is Float)(cast raw:Float) else Math.NaN;
		if (Math.isNaN(numeric) || Math.ffloor(numeric) != numeric || numeric.toInt() != expected)
			throw new InternalError('$path has an unsupported version "$raw" (the format is version $expected)');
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
	 * missing key means.
	 */
	public static function sameValue(json:Dynamic, toml:Dynamic):Bool {
		if (json is Array) {
			if (!(toml is Array))
				return false;
			var left:Array<Dynamic> = cast json, right:Array<Dynamic> = cast toml;
			if (left.length != right.length)
				return false;
			for (index in 0...left.length)
				if (!sameValue(left[index], right[index]))
					return false;
			return true;
		}
		if (isObject(json)) {
			if (!isObject(toml))
				return false;
			var fields =
				[for (field in DynamicAccess.fields(json)) if (DynamicAccess.field(json, field) != null) field];
			if (fields.length != DynamicAccess.fields(toml).length)
				return false;
			for (field in fields)
				if (!DynamicAccess.hasField(toml, field)
					|| !sameValue(DynamicAccess.field(json, field), DynamicAccess.field(toml, field)))
					return false;
			return true;
		}
		return json == toml;
	}
}

/**
 * A JSON or TOML table checked to be one (`ManifestSchema.isObject`), read by typed field accessors. `context` names the
 * table in errors: an error reads `$context requires a non-empty "name" string`.
 *
 * A field counts as left out when it is missing or null, except for `has`, which says whether the table names it at all.
 */
class ManifestObject {
	final raw:Dynamic;

	/** What errors call this table: the file's path, or the path and the table's place in it. */
	public final context:String;

	function new(raw:Dynamic, context:String) {
		this.raw = raw;
		this.context = context;
	}

	/** The JSON object `content` holds; `kind` names the file in a parse error (`registry index`). */
	public static function parseJson(content:String, path:String, ?kind:String):ManifestObject {
		var parsed:Dynamic;
		try {
			parsed = DynamicJson.parse(content);
		} catch (error:Exception) {
			throw new InternalError('Could not parse ${kind == null ? "" : kind + " "}$path: ${error}');
		}
		return of(parsed, path);
	}

	/** `raw` as a table named `path` in errors; `label` names the field it came from when it is not one. */
	public static function of(raw:Dynamic, path:String, ?label:String):ManifestObject {
		if (!ManifestSchema.isObject(raw))
			throw new InternalError(label == null
				? '$path must contain a JSON object' : '$path "$label" must be an object');
		return new ManifestObject(raw, path);
	}

	/** `raw` as a table named `context` in errors, or null when it is not a table (for a caller that reports that itself). */
	public static function tryOf(raw:Dynamic, context:String):Null<ManifestObject>
		return ManifestSchema.isObject(raw) ? new ManifestObject(raw, context) : null;

	/** The same table, named `context` in errors. */
	public function within(context:String):ManifestObject
		return new ManifestObject(raw, context);

	/** Whether the table names `field`, even as null. */
	public function has(field:String):Bool
		return DynamicAccess.hasField(raw, field);

	public function keys():Array<String>
		return DynamicAccess.fields(raw);

	/** `field`'s value unchecked, for a value of more than one shape; null when it is left out. */
	public function rawField(field:String):Dynamic
		return DynamicAccess.field(raw, field);

	public function requiredString(field:String):String
		return nonEmptyString(rawField(field), field);

	/** `field`, a non-empty string, or `fallback` when it is left out. */
	public function optionalString(field:String, fallback:String):String {
		var value:Dynamic = rawField(field);
		return value == null ? fallback : nonEmptyString(value, field);
	}

	/** `field`, a non-empty string, or null when it is left out. */
	public function optionalNullableString(field:String):Null<String> {
		var value:Dynamic = rawField(field);
		return value == null ? null : nonEmptyString(value, field);
	}

	/** `field`, any string (an empty one too), or null when it is left out. */
	public function nullableString(field:String):Null<String> {
		var value:Dynamic = rawField(field);
		if (value == null)
			return null;
		if (!(value is String))
			throw new InternalError('$context "$field" must be a string');
		return cast value;
	}

	public function optionalBool(field:String, fallback:Bool):Bool {
		var value:Dynamic = rawField(field);
		if (value == null)
			return fallback;
		if (!(value is Bool))
			throw new InternalError('$context "$field" must be a boolean');
		return cast value;
	}

	/** `field`, an integer: a fraction (`1.5`), a string (`"1"`) or a left-out field is an error. */
	public function requiredInt(field:String):Int {
		var value:Dynamic = rawField(field);
		if (!(value is Int))
			throw new InternalError('$context "$field" must be an integer');
		return cast value;
	}

	/** `field`, any number, or null when it is left out; a caller that needs a whole number checks the fraction itself. */
	public function optionalNumber(field:String):Null<Float> {
		var value:Dynamic = rawField(field);
		if (value == null)
			return null;
		if (value is Int) {
			var whole:Int = cast value;
			return whole;
		}
		if (!(value is Float))
			throw new InternalError('$context "$field" must be a number');
		var number:Float = cast value;
		return number;
	}

	/** `field`, an array of values of any shape, or null when it is left out. */
	public function optionalArray(field:String):Null<Array<Dynamic>> {
		var value:Dynamic = rawField(field);
		if (value == null)
			return null;
		if (!(value is Array))
			throw new InternalError('$context "$field" must be an array');
		return cast value;
	}

	/** `field`, an array of non-empty strings, or a copy of `fallback` when it is left out. */
	public function stringArray(field:String, fallback:Array<String>):Array<String> {
		var value:Dynamic = rawField(field);
		if (value == null)
			return fallback.copy();
		if (!(value is Array))
			throw new InternalError('$context "$field" must be an array of strings');
		var result:Array<String> = [];
		for (item in (cast value:Array<Dynamic>)) {
			if (!(item is String) || (cast item:String).isEmpty())
				throw new InternalError('$context "$field" must contain only non-empty strings');
			result.push(cast item);
		}
		return result;
	}

	/** The table at `field`, named like this one in errors, or null when it is left out; `label` names it when it is not a table. */
	public function optionalObject(field:String, ?label:String):Null<ManifestObject> {
		var value:Dynamic = rawField(field);
		if (value == null)
			return null;
		if (!ManifestSchema.isObject(value))
			throw new InternalError('$context "${label == null ? field : label}" must be an object');
		return new ManifestObject(value, context);
	}

	public function requiredObject(field:String, ?label:String):ManifestObject {
		var value = optionalObject(field, label);
		if (value == null)
			throw new InternalError('$context "${label == null ? field : label}" must be an object');
		return value;
	}

	/** The table's `version`, which must be `expected`; one left out is `optionalDefault`, or an error without one. */
	public function requireVersion(expected:Int, ?optionalDefault:Int):Int {
		var value:Dynamic = rawField("version");
		if (value == null && optionalDefault != null)
			return optionalDefault;
		return ManifestSchema.requireVersion(value, expected, context);
	}

	function nonEmptyString(value:Dynamic, field:String):String {
		if (!(value is String) || (cast value:String).isEmpty())
			throw new InternalError('$context requires a non-empty "$field" string');
		return cast value;
	}
}
