package profiler;

import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.JsonValues;
import std.json.JsonObject;
import std.json.JsonValue;

typedef ProfilerConnectOptions = {
	var host:String;
	var port:Int;
	var timeoutSeconds:Float;
	var maxEntries:Int;
	var token:Null<String>;
	var leafCapacity:Null<Int>;
	var eventCapacity:Null<Int>;
}

typedef ProfilerStartOptions = {
	var sampleRate:Int;
	var pollIntervalMs:Int;
	var allocationInterval:Int;
	var sources:Int;
}

/**
	The `arguments` of a `haxeon.profiler.*` command, which a client sent: the one place the profiler reads a client's JSON. The
	first argument holds the options. Each reader checks the types of the command's own options and ignores the others.
 **/
class ProfilerArguments {
	/** The first argument's fields; null when there is none, or it is no object and so holds no option. */
	final options:Null<JsonObject>;

	public function new(arguments:Array<JsonValue>)
		options = arguments.length == 0 ? null : arguments[0].asObject();

	public function connect():ProfilerConnectOptions
		return {
			host: stringOption("host", "127.0.0.1"),
			port: requiredInt("port"),
			timeoutSeconds: floatOption("timeoutSeconds", 5.0),
			maxEntries: intOption("maxEntries", 100),
			token: optionalString("token"),
			leafCapacity: has("leafCapacity") ? requiredInt("leafCapacity") : null,
			eventCapacity: has("eventCapacity") ? requiredInt("eventCapacity") : null
		};

	public function start():ProfilerStartOptions
		return {
			sampleRate: intOption("sampleRate", 1000),
			pollIntervalMs: intOption("pollIntervalMs", 100),
			allocationInterval: intOption("allocationInterval", 0),
			sources: intOption("sources", 0)
		};

	/** The `path` of `captureStart`, empty when it is left out. */
	public function capturePath():String
		return stringOption("path", "");

	function has(name:String):Bool
		return options?.has(name) == true;

	/** The option `name`, null when left out or `null`. */
	function option(name:String):Null<JsonValue>
		return JsonValues.present(options?.field(name));

	function requiredInt(name:String):Int {
		var value = JsonText.intOf(option(name));
		if (value == null)
			throw new InternalError('Profiler option "$name" must be an integer');
		return value;
	}

	function intOption(name:String, fallback:Int):Int
		return has(name) ? requiredInt(name) : fallback;

	function floatOption(name:String, fallback:Float):Float {
		if (!has(name))
			return fallback;
		var value = option(name)?.asNumber();
		if (value == null)
			throw new InternalError('Profiler option "$name" must be numeric');
		return value;
	}

	function stringOption(name:String, fallback:String):String {
		if (!has(name))
			return fallback;
		var value = option(name)?.asText();
		if (value == null)
			throw new InternalError('Profiler option "$name" must be a string');
		return value;
	}

	/** As `stringOption`, but null when left out or `null`. */
	function optionalString(name:String):Null<String>
		return option(name) == null ? null : stringOption(name, "");
}
