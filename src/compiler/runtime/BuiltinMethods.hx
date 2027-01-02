package compiler.runtime;

import compiler.core.StdlibNames;
import std.thread.Once;

/**
	The methods and statics of the built-in types, declared in `std.builtin` (ADR 0007, sections 21 and 26; ADR 0020): the
	dependency scanner loads a type's module when a source names one of its methods, and the typer types a call or a method
	value by the module's function, with the receiver as its first argument. A static, marked `@:onType` in the module, is
	named on the type (`Int.MAX`): the scanner loads the module, and the canonical program names the module's member
	(`staticOf`). A compiler test checks each list against its module.
 **/
class BuiltinMethods {
	/**
		Each module, with the type it is for, the methods it gives the type, and the statics it gives it (`@:onType`). A type's
		methods may be split across modules, each loaded only where a source calls one of its methods; the type's first module
		gives its statics and its Haxe compatibility class.
	 **/
	public static final MODULES:Array<{
		module:String,
		type:String,
		?compat:String,
		methods:Array<String>,
		statics:Array<String>
	}> = [
		{
			module: StdlibNames.STRING_METHODS,
			type: "String",
			statics: ["fromCharCode"],
			methods: [
				"startsWith", "endsWith", "removePrefix", "removeSuffix", "isEmpty", "trim", "trimStart", "trimEnd",
				"replace", "padStart", "padEnd", "repeat", "lines", "startIndex", "endIndex", "indexAfter",
				"indexBefore", "codePointAt", "find", "contains", "findLast", "splitOnce", "splitOnceLast", "slice",
				"byteLength", "codePointCount", "codePoints", "utf8Bytes", "utf16Units", "indices", "graphemes",
				"toLowerCase", "toUpperCase", "split"
			]
		},
		// Apart from the String methods every program calls, so that the span types load only with a call of one of these.
		{
			module: StdlibNames.STRING_SPAN_METHODS,
			type: "String",
			statics: [],
			methods: ["writeUtf8"]
		},
		{
			module: StdlibNames.STRING_VIEW_METHODS,
			type: "String",
			statics: [],
			methods: ["view"]
		},
		{
			module: StdlibNames.ARRAY_METHODS,
			type: "Array",
			statics: [],
			methods: [
				"push", "add", "unshift", "pop", "shift", "insert", "remove", "contains", "indexOf", "exists", "resize",
				"truncate", "reserve",
				"reverse", "copy", "concat", "slice", "splice", "sort", "iterator", "filter", "map", "join",
				"lastIndexOf",
				"keyValueIterator", "fold", "sum", "any", "all", "count", "find", "findIndex", "flatMap"
			]
		},
		{
			module: StdlibNames.ITERATOR_METHODS,
			type: "Iterator",
			statics: [],
			methods: [
				"map", "filter", "take", "skip", "takeWhile", "skipWhile", "fold", "sum", "any", "all", "count",
				"find", "forEach", "toArray"
			]
		},
		{
			module: StdlibNames.MAP_METHODS,
			type: "Map",
			statics: [],
			methods: [
				"set", "get", "exists", "remove", "keys", "values", "iterator", "keyArray", "valueArray", "copy",
				"clear", "size", "reserve", "toString", "keyValueIterator"
			]
		},
		{
			module: StdlibNames.INT_METHODS,
			type: "Int",
			statics: ["MIN", "MAX", "parse"],
			methods: ["abs", "min", "max", "clamp", "sign"]
		},
		{
			module: StdlibNames.INT64_METHODS,
			type: "Int64",
			// Haxe's class of the name, whose helpers (`make`, `ofInt`) ported code imports (ADR 0007 section 26).
			compat: StdlibNames.INT64,
			statics: ["MIN", "MAX", "parse", "fromHalves"],
			methods: ["abs", "min", "max", "clamp", "sign", "toInt", "toFloat"]
		},
		{module: StdlibNames.INT8_METHODS, type: "Int8", statics: ["MIN", "MAX"], methods: []},
		{module: StdlibNames.UINT8_METHODS, type: "UInt8", statics: ["MIN", "MAX"], methods: []},
		{module: StdlibNames.INT16_METHODS, type: "Int16", statics: ["MIN", "MAX"], methods: []},
		{module: StdlibNames.UINT16_METHODS, type: "UInt16", statics: ["MIN", "MAX"], methods: []},
		{module: StdlibNames.UINT32_METHODS, type: "UInt32", statics: ["MIN", "MAX"], methods: []},
		{module: StdlibNames.UINT64_METHODS, type: "UInt64", statics: ["MIN", "MAX"], methods: []},
		{
			module: StdlibNames.FLOAT_METHODS,
			type: "Float",
			statics: ["PI", "E", "POSITIVE_INFINITY", "NEGATIVE_INFINITY", "NaN", "parse"],
			methods: [
				"abs", "min", "max", "clamp", "floor", "ceil", "round", "roundTo", "truncate", "toInt", "toInt64",
				"sqrt", "pow", "exp", "log", "sin", "cos", "tan", "atan2", "isNaN", "isFinite"
			]
		},
		{
			module: StdlibNames.FLOAT32_METHODS,
			type: "Float32",
			statics: ["MIN", "MAX", "PI", "E", "POSITIVE_INFINITY", "NEGATIVE_INFINITY", "NaN"],
			methods: [
				"abs", "min", "max", "clamp", "floor", "ceil", "round", "truncate", "isNaN", "isFinite", "toFloat",
				"toInt"
			]
		}
	];

	/**
	 * The member of a built-in type's module that `owner.member` names, when `owner` is a built-in type and `member` one of its
	 * statics (`Int.MAX` is `std.builtin.IntMethods.MAX`); null otherwise.
	 */
	public static function staticOf(owner:String, member:String):Null<String> {
		var entry = entryOf(owner);
		return entry == null || entry.statics.indexOf(member) < 0 ? null : entry.module + "." + member;
	}

	/** `staticOf` for the dotted name `path`, read as owner and member: `Int.MAX`. */
	public static inline function staticOfPath(path:String):Null<String>
		return staticPaths.get(buildStaticPaths).get(path);

	/**
	 * The built-in static that the dotted call `name` calls a method of (`Int.MIN.abs`: `Int.MIN`), as `staticOf` names it. A
	 * name is cut only when it starts with a built-in type's, so a call of any other allocates nothing here.
	 */
	public static function staticReceiverOf(name:String):Null<String> {
		var dot = name.findLast(".");
		return dot == null || dot == name.startIndex()
			|| !startsWithType(name) ? null : staticOfPath(name.slice(name.startIndex(), dot));
	}

	/** The statics of the built-in type `type`, or null when it is not one. */
	public static function staticsOf(type:String):Null<Array<String>> {
		var entry = entryOf(type);
		return entry == null ? null : entry.statics;
	}

	/** Haxe's class of the built-in type `type`'s name, which ported code imports for Haxe's helpers (`haxe.Int64`), if any. */
	public static function compatOf(type:String):Null<String> {
		var entry = entryOf(type);
		return entry == null ? null : entry.compat;
	}

	/** Whether `name` is a built-in type's, which names no module: a dotted name it starts names the type's members. */
	public static inline function isType(name:String):Bool
		return entryOf(name) != null;

	/** Built on first compiler lookup so CLI commands that never compile pay nothing at startup. */
	static final staticPaths = new Once<Map<String, String>>();

	static function buildStaticPaths():Map<String, String> {
		var paths:Map<String, String> = [];
		for (entry in MODULES)
			for (name in entry.statics)
				paths.set(entry.type + "." + name, entry.module + "." + name);
		return paths;
	}

	static function entryOf(type:String):Null<{
		module:String,
		type:String,
		?compat:String,
		methods:Array<String>,
		statics:Array<String>
	}> {
		for (entry in MODULES)
			if (entry.type == type)
				return entry;
		return null;
	}

	/** Whether `name` starts with a built-in type's name and a dot, read in place. */
	static function startsWithType(name:String):Bool {
		for (entry in MODULES) {
			var length = entry.type.byteLength();
			if (name.byteLength() > length && name.utf8Bytes().get(length) == ".".code
				&& name.startsWith(entry.type))
				return true;
		}
		return false;
	}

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

	/** The module that gives the built-in type `type` the method `name`, or null when none does. */
	public static function moduleGiving(type:String, name:String):Null<String> {
		for (entry in MODULES)
			if (entry.type == type && entry.methods.indexOf(name) >= 0)
				return entry.module;
		return null;
	}

	/** The modules that give the built-in type `type` its methods. */
	public static function modulesOf(type:String):Array<String>
		return [for (entry in MODULES) if (entry.type == type) entry.module];

	/** The modules that give a method `name`, for a call the scanner cannot type yet. */
	public static function modulesGiving(name:String):Array<String>
		return [for (entry in MODULES) if (entry.methods.indexOf(name) >= 0) entry.module];

	static final EMPTY_MODULES:std.collections.ReadonlyArray<String> = [];

	/** The modules that give a method named as the last part of the dotted `path`, read in place. */
	public static function modulesGivingLastOf(path:String):std.collections.ReadonlyArray<String> {
		if (!path.contains("."))
			return EMPTY_MODULES;
		var result:Null<Array<String>> = null;
		for (entry in MODULES)
			if (endsWithMember(path, entry.methods)) {
				if (result == null)
					result = [];
				result.push(entry.module);
			}
		return result == null ? EMPTY_MODULES : result;
	}

	/** Whether the last part of the dotted `path` is one of `members`, read in place. */
	static function endsWithMember(path:String, members:Array<String>):Bool {
		for (method in members) {
			var dot = path.byteLength() - method.byteLength() - 1;
			if (dot >= 0 && path.utf8Bytes().get(dot) == ".".code && path.endsWith(method))
				return true;
		}
		return false;
	}

	/** Whether `module` is one of `MODULES`. */
	public static function givesMethods(module:String):Bool {
		for (entry in MODULES)
			if (entry.module == module)
				return true;
		return false;
	}
}
