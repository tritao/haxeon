package editor.debug;

/**
 * The part of the Debug Adapter Protocol the adapter reads: the arguments of the requests it answers, with their names in the
 * specification (https://microsoft.github.io/debug-adapter-protocol/specification). Its answers are built where they are sent.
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
