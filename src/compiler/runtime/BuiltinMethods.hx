package compiler.runtime;

import compiler.core.StdlibNames;

/**
	The methods of the built-in types, declared in `std.builtin` (ADR 0007, section 21; ADR 0020): the dependency scanner
	loads a type's module when a source names one of its methods, and the typer types a call or a method value by the
	module's function, with the receiver as its first argument. A compiler test checks each list against its module's
	functions.
**/
class BuiltinMethods {
	/** Each module, with the methods it gives its type. */
	public static final MODULES:Array<{module:String, methods:Array<String>}> = [
		{
			module: StdlibNames.STRING_METHODS,
			methods: [
				"startsWith", "endsWith", "removePrefix", "isEmpty", "trim", "trimStart", "trimEnd", "replace",
				"padStart", "padEnd",
				"repeat", "lines", "startIndex", "endIndex", "indexAfter", "indexBefore", "codePointAt", "find",
				"contains",
				"findLast",
				"slice", "byteLength", "codePointCount", "codePoints", "utf8Bytes", "utf16Units", "indices",
				"graphemes",
				"toLowerCase", "toUpperCase", "charAt", "charCodeAt", "indexOf", "lastIndexOf", "substr", "substring",
				"split"
			]
		},
		{
			module: StdlibNames.ARRAY_METHODS,
			methods: [
				"push", "add", "unshift", "pop", "shift", "insert", "remove", "contains", "indexOf", "exists", "resize",
				"truncate",
				"reverse", "copy", "concat", "slice", "splice", "sort", "iterator", "filter", "map", "join",
				"lastIndexOf",
				"keyValueIterator", "fold", "any", "all", "count", "find", "findIndex", "flatMap"
			]
		},
		{
			module: StdlibNames.ITERATOR_METHODS,
			methods: ["map", "filter", "fold", "any", "all", "count", "find", "toArray"]
		},
		{
			module: StdlibNames.MAP_METHODS,
			methods: [
				"set", "get", "exists", "remove", "keys", "values", "iterator", "keyArray", "valueArray", "copy",
				"clear", "size", "toString", "keyValueIterator"
			]
		},
		{module: StdlibNames.INT_METHODS, methods: ["abs", "min", "max", "clamp", "sign"]},
		{module: StdlibNames.INT64_METHODS, methods: ["abs", "min", "max", "clamp", "sign", "toInt", "toFloat"]},
		{
			module: StdlibNames.FLOAT_METHODS,
			methods: [
				"abs", "min", "max", "clamp", "floor", "ceil", "round", "truncate", "toInt", "toInt64", "sqrt", "pow",
				"exp",
				"log", "sin",
				"cos",
				"tan", "atan2", "isNaN", "isFinite"
			]
		}
	];

	/** Whether `module` declares a built-in type's methods. */
	public static function declares(module:String):Bool {
		for (entry in MODULES)
			if (entry.module == module)
				return true;
		return false;
	}

	/** Whether `module`, one of `MODULES`, gives the method `name`. */
	public static function provides(module:String, name:String):Bool {
		for (entry in MODULES)
			if (entry.module == module)
				return entry.methods.indexOf(name) >= 0;
		return false;
	}

	/** The modules that give a method `name`, for a call the scanner cannot type yet. */
	public static function modulesGiving(name:String):Array<String>
		return [for (entry in MODULES) if (entry.methods.indexOf(name) >= 0) entry.module];

	/** The modules that give a method named as the last part of the dotted `path`, read in place. */
	public static function modulesGivingLastOf(path:String):Array<String>
		return [for (entry in MODULES) if (endsWithMember(path, entry.methods)) entry.module];

	/** Whether the last part of the dotted `path` is one of `members`, read in place. */
	static function endsWithMember(path:String, members:Array<String>):Bool {
		for (method in members) {
			var dot = path.length - method.length - 1;
			if (dot >= 0 && StringTools.fastCodeAt(path, dot) == ".".code && StringTools.endsWith(path, method))
				return true;
		}
		return false;
	}
}
