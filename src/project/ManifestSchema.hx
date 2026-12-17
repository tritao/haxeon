package project;

import compiler.core.InternalError;

/** Checks shared by the parsers of manifests, lockfiles and registry indexes. */
@:nullSafety(Strict)
class ManifestSchema {
	/** Whether `value` is a table: `Reflect.isObject` is true of a string and an array too. */
	public static function isObject(value:Dynamic):Bool
		return value != null && Reflect.isObject(value) && !(value is Array) && !(value is String);

	/**
	 * The format version `raw` gives, which must be the integer `expected`. A fraction (`1.5`), a string (`"1"`) or a missing
	 * version is an error, where `Std.int` would have taken `1.5` and `"1"` for 1.
	 */
	public static function requireVersion(raw:Dynamic, expected:Int, path:String):Int {
		var numeric:Float = if (raw is Int)(cast raw:Int) else if (raw is Float)(cast raw:Float) else Math.NaN;
		if (Math.isNaN(numeric) || Math.ffloor(numeric) != numeric || Std.int(numeric) != expected)
			throw new InternalError('$path has an unsupported version "$raw" (the format is version $expected)');
		return expected;
	}

	/** Rejects a `value` that is not a single file name: empty, `.`, `..`, or with a path separator. */
	public static function validatePathSegment(value:Null<String>, label:String):Void {
		if (value == null || value.length == 0 || value == "." || value == ".." || value.indexOf("/") >= 0
			|| value.indexOf("\\") >= 0)
			throw new InternalError('Invalid $label "$value"');
	}
}
