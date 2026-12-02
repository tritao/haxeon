package haxeon.agent;

/**
	The one place agentkit touches untyped JSON. Model output and tool arguments
	arrive as JSON text, so this wrapper parses once and exposes typed lookups;
	nothing else in the package handles `Dynamic`.
**/
class JsonObject {
	final value:Dynamic;

	function new(value:Dynamic)
		this.value = value;

	/** Parses a JSON object, or returns null for malformed text and non-object values. */
	public static function parse(text:String):Null<JsonObject> {
		if (text == null)
			return null;
		var parsed:Dynamic = null;
		try
			parsed = haxe.Json.parse(text)
		catch (_:Dynamic)
			return null;
		return isObject(parsed) ? new JsonObject(parsed) : null;
	}

	static function isObject(candidate:Dynamic):Bool
		return candidate != null && !(candidate is String) && !(candidate is Array)
			&& !(candidate is Bool)
			&& !(candidate is Float) && !(candidate is Int);

	/** Canonical JSON text for this object. */
	public function toString():String
		return haxe.Json.stringify(value);

	/** Whether the object has a field `name`. */
	public function has(name:String):Bool
		return Reflect.hasField(value, name) && Reflect.field(value, name) != null;

	/** Field `name` as a string, or `fallback` when it is missing or not a string. */
	public function string(name:String, fallback:String = ""):String {
		var field:Dynamic = Reflect.field(value, name);
		return (field is String) ? field : fallback;
	}

	/** Field `name` as an integer, truncating a float, or `fallback` when it is not a number. */
	public function int(name:String, fallback:Int = 0):Int {
		var field:Dynamic = Reflect.field(value, name);
		return (field is Int) ? field : (field is Float) ? (field:Float).toInt() : fallback;
	}

	/** Field `name` as a boolean, or `fallback` when it is not one. */
	public function bool(name:String, fallback:Bool = false):Bool {
		var field:Dynamic = Reflect.field(value, name);
		return (field is Bool) ? field : fallback;
	}

	/** Field `name` as an object, or null when it is not one. */
	public function object(name:String):Null<JsonObject> {
		var field:Dynamic = Reflect.field(value, name);
		return isObject(field) ? new JsonObject(field) : null;
	}

	/** Elements that are objects; other elements are skipped. */
	public function objects(name:String):Array<JsonObject> {
		var field:Dynamic = Reflect.field(value, name);
		var result:Array<JsonObject> = [];
		if (field is Array) {
			var items:Array<Dynamic> = field;
			for (item in items)
				if (isObject(item))
					result.push(new JsonObject(item));
		}
		return result;
	}

	/** The string elements of array field `name`; other elements are skipped. */
	public function strings(name:String):Array<String> {
		var field:Dynamic = Reflect.field(value, name);
		var result:Array<String> = [];
		if (field is Array) {
			var items:Array<Dynamic> = field;
			for (item in items)
				if (item is String)
					result.push(item);
		}
		return result;
	}
}
