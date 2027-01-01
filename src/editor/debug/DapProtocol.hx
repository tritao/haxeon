package editor.debug;

import std.json.JsonObject;
import std.json.JsonValue;

/**
 * The part of the Debug Adapter Protocol the adapter reads and writes: the arguments of the requests it answers, and the
 * structures of its answers, with their names in the specification
 * (https://microsoft.github.io/debug-adapter-protocol/specification). Other answers are built where they are sent.
 */
typedef LaunchArguments = {
	var ?cwd:String;
	var ?args:Array<String>;
	var ?noDebug:Bool;
}

typedef AttachArguments = {
	var ?cwd:String;
	var ?port:Int;
	var ?program:String;
	var ?sourceRoots:Array<String>;
}

typedef SourceArgument = {
	var ?path:String;
	var ?sourceReference:Int;
}

typedef SourceBreakpointArgument = {
	var line:Int;
	var ?column:Int;
	var ?condition:String;
	var ?logMessage:String;
}

typedef SetBreakpointsArguments = {
	var source:SourceArgument;
	var ?breakpoints:Array<SourceBreakpointArgument>;
}

typedef SetFunctionBreakpointsArguments = {
	var breakpoints:Array<{name:String, ?condition:String}>;
}

typedef SetDataBreakpointsArguments = {
	var breakpoints:Array<{?dataId:String}>;
}

typedef SetExceptionBreakpointsArguments = {
	var filters:Array<String>;
}

typedef BreakpointLocationsArguments = {
	var source:SourceArgument;
	var line:Int;
	var ?column:Int;
	var ?endLine:Int;
	var ?endColumn:Int;
}

/** Of `next`, `stepIn`, `stepOut`, `continue`, `pause`, `exceptionInfo` and `stackTrace`. */
typedef ThreadArguments = {
	var threadId:Int;
	var ?targetId:Int;
	var ?startFrame:Int;
	var ?levels:Int;
}

/** Of `scopes` and `stepInTargets`. */
typedef FrameArguments = {
	var frameId:Int;
}

typedef VariablesArguments = {
	var variablesReference:Int;
	var ?start:Int;
	var ?count:Int;
}

typedef SetVariableArguments = {
	var variablesReference:Int;
	var name:String;
	var value:String;
}

typedef DataBreakpointInfoArguments = {
	var ?variablesReference:Int;
	var name:String;
}

typedef EvaluateArguments = {
	var expression:String;
	var ?frameId:Int;
}

typedef SourceArguments = {
	var sourceReference:Int;
}

typedef ModulesArguments = {
	var ?startModule:Int;
	var ?moduleCount:Int;
}

typedef Variable = {
	var name:String;
	var value:String;
	var variablesReference:Int;
	var ?type:String;
	var ?evaluateName:String;
	var ?namedVariables:Int;
	var ?indexedVariables:Int;
}

typedef BreakpointLocation = {
	var line:Int;
	var ?column:Int;
	var ?endLine:Int;
	var ?endColumn:Int;
}

typedef StepInTarget = {
	var id:Int;
	var label:String;
}

typedef Breakpoint = {
	var verified:Bool;
	var ?message:String;
	var ?line:Int;
	var ?column:Int;
	var ?endLine:Int;
	var ?endColumn:Int;
}

typedef Source = {
	var name:String;
	var ?path:String;
	var ?sourceReference:Int;
	var ?origin:String;
	var ?presentationHint:String;
}

typedef StackFrame = {
	var id:Int;
	var name:String;
	var line:Int;
	var column:Int;
	var ?source:Source;
	var ?endLine:Int;
	var ?endColumn:Int;
}

typedef Scope = {
	var name:String;
	var variablesReference:Int;
	var expensive:Bool;
	var ?namedVariables:Int;
}

typedef DebugModule = {
	var id:String;
	var name:String;
	var ?path:String;
	var ?isOptimized:Bool;
	var ?isUserCode:Bool;
	var ?version:String;
	var ?symbolStatus:String;
	var ?addressRange:String;
	var ?revision:Int;
	var ?activeRegions:Int;
	var ?retiredRegions:Int;
	var ?sourceSnapshots:Int;
}

/**
 * A JSON object read as the types the specification gives its fields. A field left out or `null` is absent; one of another
 * type throws, and the request is answered with what it says.
 */
final class DapArguments {
	final fields:JsonObject;

	public function new(fields:JsonObject)
		this.fields = fields;

	function get(name:String):Null<JsonValue> {
		var value = fields.field(name);
		return value == null || value.match(Null) ? null : value;
	}

	/** A number with a fraction is truncated, and one beyond the `Int` range is the nearest end of it. */
	public function optionalInt(name:String):Null<Int> {
		var value = get(name);
		if (value == null)
			return null;
		return switch value {
			case Integer(whole): whole.toFloat().toInt();
			case Number(number): number.toInt();
			case Bool(flag): flag ? 1 : 0;
			default: throw new Exception('"$name" is not a number');
		}
	}

	/** An absent number is 0, which names no thread, frame or reference. */
	public function int(name:String):Int
		return optionalInt(name) ?? 0;

	public function optionalText(name:String):Null<String> {
		var value = get(name);
		if (value == null)
			return null;
		return value.asText() ?? throw new Exception('"$name" is not a string');
	}

	public function text(name:String):String
		return optionalText(name) ?? throw new Exception('"$name" is missing');

	public function optionalBool(name:String):Null<Bool> {
		var value = get(name);
		if (value == null)
			return null;
		return value.asBool() ?? throw new Exception('"$name" is not a boolean');
	}

	/** The fields of the object `name`; of a value that is no object, none. */
	public function object(name:String):DapArguments {
		var value = get(name) ?? throw new Exception('"$name" is missing');
		return of(value);
	}

	public function optionalList(name:String):Null<Array<JsonValue>> {
		var value = get(name);
		if (value == null)
			return null;
		return value.asList() ?? throw new Exception('"$name" is not an array');
	}

	public function list(name:String):Array<JsonValue>
		return optionalList(name) ?? throw new Exception('"$name" is missing');

	public function optionalStrings(name:String):Null<Array<String>> {
		var items = optionalList(name);
		return items == null
			? null : [for (item in items) item.asText() ?? throw new Exception('"$name" holds a non-string')];
	}

	public function strings(name:String):Array<String>
		return optionalStrings(name) ?? throw new Exception('"$name" is missing');

	/** The objects of the array `name`. */
	public function objects(name:String):Array<DapArguments>
		return [for (item in list(name)) item.match(Null) ? throw new Exception('"$name" holds null') : of(item)];

	static function of(value:JsonValue):DapArguments
		return new DapArguments(value.asObject() ?? JsonObject.of([]));
}

function launchArguments(args:DapArguments):LaunchArguments
	return {cwd:args.optionalText("cwd"), args:args.optionalStrings("args"), noDebug:args.optionalBool("noDebug")};

function attachArguments(args:DapArguments):AttachArguments
	return {
		cwd: args.optionalText("cwd"),
		port: args.optionalInt("port"),
		program: args.optionalText("program"),
		sourceRoots: args.optionalStrings("sourceRoots")
	};

function sourceArgument(args:DapArguments):SourceArgument {
	var source = args.object("source");
	return {path: source.optionalText("path"), sourceReference: source.optionalInt("sourceReference")};
}

function setBreakpointsArguments(args:DapArguments):SetBreakpointsArguments {
	var source = sourceArgument(args);
	var requested = args.optionalList("breakpoints") == null ? null : [for (point in args.objects("breakpoints")) {
		line: point.int("line"),
		column: point.optionalInt("column"),
		condition: point.optionalText("condition"),
		logMessage: point.optionalText("logMessage")
	}];
	return {source: source, breakpoints: requested};
}

function setFunctionBreakpointsArguments(args:DapArguments):SetFunctionBreakpointsArguments
	return {breakpoints: [for (point in args.objects("breakpoints"))
		{name: point.text("name"), condition: point.optionalText("condition")}]};

function setDataBreakpointsArguments(args:DapArguments):SetDataBreakpointsArguments
	return {breakpoints: [for (point in args.objects("breakpoints")) {dataId: point.optionalText("dataId")}]};

function setExceptionBreakpointsArguments(args:DapArguments):SetExceptionBreakpointsArguments
	return {filters: args.strings("filters")};

function breakpointLocationsArguments(args:DapArguments):BreakpointLocationsArguments
	return {
		source: sourceArgument(args),
		line: args.int("line"),
		column: args.optionalInt("column"),
		endLine: args.optionalInt("endLine"),
		endColumn: args.optionalInt("endColumn")
	};

function threadArguments(args:DapArguments):ThreadArguments
	return {
		threadId: args.int("threadId"),
		targetId: args.optionalInt("targetId"),
		startFrame: args.optionalInt("startFrame"),
		levels: args.optionalInt("levels")
	};

function frameArguments(args:DapArguments):FrameArguments
	return {frameId: args.int("frameId")};

function variablesArguments(args:DapArguments):VariablesArguments
	return {
		variablesReference: args.int("variablesReference"),
		start: args.optionalInt("start"),
		count: args.optionalInt("count")
	};

function setVariableArguments(args:DapArguments):SetVariableArguments
	return {variablesReference: args.int("variablesReference"), name: args.text("name"), value: args.text("value")};

function dataBreakpointInfoArguments(args:DapArguments):DataBreakpointInfoArguments
	return {variablesReference: args.optionalInt("variablesReference"), name: args.optionalText("name") ?? ""};

function evaluateArguments(args:DapArguments):EvaluateArguments
	return {expression: args.text("expression"), frameId: args.optionalInt("frameId")};

function sourceArguments(args:DapArguments):SourceArguments
	return {sourceReference: args.int("sourceReference")};

function modulesArguments(args:DapArguments):ModulesArguments
	return {startModule: args.optionalInt("startModule"), moduleCount: args.optionalInt("moduleCount")};

function variableRecord(variable:Variable):JsonRecord
	return new JsonRecord().text("evaluateName", variable.evaluateName)
		.int("indexedVariables", variable.indexedVariables)
		.text("name", variable.name)
		.int("namedVariables", variable.namedVariables)
		.text("type", variable.type)
		.text("value", variable.value)
		.int("variablesReference", variable.variablesReference);

function locationRecord(location:BreakpointLocation):JsonRecord
	return new JsonRecord().int("column", location.column)
		.int("endColumn", location.endColumn)
		.int("endLine", location.endLine)
		.int("line", location.line);

function stepInTargetRecord(target:StepInTarget):JsonRecord
	return new JsonRecord().int("id", target.id).text("label", target.label);

function breakpointRecord(breakpoint:Breakpoint):JsonRecord
	return new JsonRecord().int("column", breakpoint.column)
		.int("endColumn", breakpoint.endColumn)
		.int("endLine", breakpoint.endLine)
		.int("line", breakpoint.line)
		.text("message", breakpoint.message)
		.bool("verified", breakpoint.verified);

function sourceRecord(source:Source):JsonRecord
	return new JsonRecord().text("name", source.name)
		.text("origin", source.origin)
		.text("path", source.path)
		.text("presentationHint", source.presentationHint)
		.int("sourceReference", source.sourceReference);

function stackFrameRecord(frame:StackFrame):JsonRecord {
	var source = frame.source;
	return new JsonRecord().int("column", frame.column)
		.int("endColumn", frame.endColumn)
		.int("endLine", frame.endLine)
		.int("id", frame.id)
		.int("line", frame.line)
		.text("name", frame.name)
		.record("source", source == null ? null : sourceRecord(source));
}

function scopeRecord(scope:Scope):JsonRecord
	return new JsonRecord().bool("expensive", scope.expensive)
		.text("name", scope.name)
		.int("namedVariables", scope.namedVariables)
		.int("variablesReference", scope.variablesReference);

function moduleRecord(module:DebugModule):JsonRecord
	return new JsonRecord().int("activeRegions", module.activeRegions)
		.text("addressRange", module.addressRange)
		.text("id", module.id)
		.bool("isOptimized", module.isOptimized)
		.bool("isUserCode", module.isUserCode)
		.text("name", module.name)
		.text("path", module.path)
		.int("retiredRegions", module.retiredRegions)
		.int("revision", module.revision)
		.int("sourceSnapshots", module.sourceSnapshots)
		.text("symbolStatus", module.symbolStatus)
		.text("version", module.version);
