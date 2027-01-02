import compiler.core.JsonValues;
import platform.HostSystem;
import platform.HostFiles;
import std.fs.Files;
import std.time.Clock;
import std.text.StringBuilder;
import compiler.core.Paths;
import editor.debug.AdapterLoop.LoopTimer;
import editor.debug.Api;
import editor.debug.DapConnection.DapRequest;
import editor.debug.DapProtocol.DapArguments;
import editor.debug.DapProtocol;
import editor.debug.bytecode.Data;
import std.process.ExitStatus;
using editor.debug.bytecode.Tools;
import runtime.NumberText;
import std.json.JsonObject;
import std.regex.Regex;

enum VarValue {
	VScope(frame:FrameRef);
	VValue(v:Value, evalName:Null<String>);
	VUnkownFile(file:String);
	VCompiledSource(content:std.bytes.Bytes);
	VObjFields(v:Value, o:editor.debug.bytecode.Data.ObjPrototype, evalName:Null<String>);
	VStatics(cl:String);
	VStack(stack:Array<Debugger.StackInfo>);
}

/** What a DAP frame id names: frame `index` of `thread`'s stack. */
typedef FrameRef = {
	final thread:Int;
	final index:Int;
}

typedef DataBreakpointHandle = {
	var id:String;
	var address:Debugger.Address;
	var ownerThread:Null<Int>;
	var ownerFrame:Null<Pointer>;
}

typedef ActiveDataBreakpoint = {
	var handle:DataBreakpointHandle;
	var watch:Debugger.WatchPoint;
}

typedef SourceBreakpoint = {
	var line:Int;
	var column:Null<Int>;
	var condition:Null<String>;
	var logMessage:Null<String>;
}

/** What `haxeon run --launch-plan` writes. **/
typedef LaunchPlan = {
	var command:String;
	var arguments:Array<String>;
	var cwd:String;
	var program:String;
	var classPaths:Array<String>;
	var environment:JsonObject;
}

/**
	The debug adapter: answers the client's requests (`DapConnection`) with the debugger (`Debugger`). A launch builds the project with
	`haxeon run --launch-plan`, starts what the plan says with the VM held for a debugger, and connects to its debug port.
 **/
class DebugAdapter {

	static var UID = 0;
	static inline final CONNECTION_TIMEOUT = 10.0;
	static inline final DEFAULT_PORT = 6112;
	static inline final NOT_DEBUGGING = "No program is being debugged";

	final haxeon:String;
	final loop:AdapterLoop;
	final client = new DapConnection();

	var isSessionActive(default, set):Bool = false;
	var stepInTargetIds:Map<Int, Int> = [];
	var nextStepInTargetId = 1;
	var breakOnlyActive(default, set):Bool = false;

	/** The build of a launch, while it runs. **/
	var building:Null<TargetProcess>;
	/** The launched program; null when attached to one. **/
	var proc:Null<TargetProcess>;
	var disconnected = false;
	var workspaceDirectory = "";
	var classPath:Array<String> = [];
	var programPath = "";
	var moduleEventsReady = false;
	var reportedModuleStates:Map<String, String> = [];

	/** The debugger while it is attached to the program. **/
	var attached:Null<Debugger>;
	/** `attached`, where a request needs it. **/
	var dbg(get, never):Debugger;
	/** Looks, while the program is stopped, whether it was killed. **/
	var timer:Null<LoopTimer>;
	var shouldRun = false;

	/** How long one look for the program's next stop may wait, which is how long a request can then wait to be read. **/
	static inline final WAIT_SECONDS = 0.005;

	/** The launch or attach that is yet to be answered, and the directory of the launch's plan. **/
	var starting:Null<DapRequest>;
	var scratch:Null<std.fs.TempDir>;

	/** The frames of the current stop, by id, and the id of each by thread and index. **/
	var frameRefs:Map<Int, FrameRef> = [];
	var frameIds:Map<String, Int> = [];

	var varsValues:Map<Int, VarValue> = [];
	var dataBreakpointGeneration = 1;
	var nextDataBreakpointId = 0;
	var dataBreakpointHandles:Map<String, DataBreakpointHandle> = [];
	final breakPos:Map<String, Array<SourceBreakpoint>> = [];
	var activeDataBreakpoints:Array<ActiveDataBreakpoint> = [];
	var retiringDataBreakpoints:Array<ActiveDataBreakpoint> = [];
	var isPause = false;
	var threads:Map<Int, Bool> = [];

	static final isWindows = HostSystem.isWindows();

	/** `haxeon` is the command that builds the projects to launch. **/
	public function new(haxeon:String) {
		this.haxeon = haxeon;
		loop = new AdapterLoop(function(error) errorMessage("Debugger error: " + error.message
			+ std.StackTrace.format(error.stackTrace)));
	}

	function get_dbg():Debugger
		return attached ?? throw new Exception(NOT_DEBUGGING);

	/** Serves the client until it disconnects or closes its end. **/
	public function serve() {
		client.listen(loop, handle, shutdown);
		loop.run();
	}

	function handle(request:DapRequest) {
		try dispatch(request) catch (error:Exception) client.fail(request, error.message);
	}

	function dispatch(request:DapRequest) {
		var args = new DapArguments(request.arguments);
		switch (request.command) {
			case "launch", "attach" if (starting != null || attached != null || proc != null):
				client.fail(request, "A program is already being debugged");
			case "initialize": initializeRequest(request);
			case "launch": launchRequest(request, DapProtocol.launchArguments(args));
			case "attach": attachRequest(request, DapProtocol.attachArguments(args));
			case "disconnect": disconnectRequest(request);
			case command if (attached == null): withoutDebugger(request, command);
			case "stackTrace", "scopes", "variables", "setVariable", "evaluate", "exceptionInfo", "dataBreakpointInfo",
				"stepIn",
				"stepInTargets", "next", "stepOut" if (running()):
				client.fail(request, "The program is running");
			case "breakpointLocations": breakpointLocationsRequest(request,
				DapProtocol.breakpointLocationsArguments(args));
			case "setBreakpoints": setBreakPointsRequest(request, DapProtocol.setBreakpointsArguments(args));
			case "setFunctionBreakpoints": setFunctionBreakPointsRequest(request,
				DapProtocol.setFunctionBreakpointsArguments(args));
			case "setExceptionBreakpoints": setExceptionBreakPointsRequest(request,
				DapProtocol.setExceptionBreakpointsArguments(args));
			case "dataBreakpointInfo": dataBreakpointInfoRequest(request,
				DapProtocol.dataBreakpointInfoArguments(args));
			case "setDataBreakpoints": setDataBreakpointsRequest(request,
				DapProtocol.setDataBreakpointsArguments(args));
			case "configurationDone": configurationDoneRequest(request);
			case "threads": threadsRequest(request);
			case "stackTrace": stackTraceRequest(request, DapProtocol.threadArguments(args));
			case "scopes": scopesRequest(request, DapProtocol.frameArguments(args));
			case "variables": variablesRequest(request, DapProtocol.variablesArguments(args));
			case "setVariable": setVariableRequest(request, DapProtocol.setVariableArguments(args));
			case "evaluate": evaluateRequest(request, DapProtocol.evaluateArguments(args));
			case "source": sourceRequest(request, DapProtocol.sourceArguments(args));
			case "loadedSources": loadedSourcesRequest(request);
			case "modules": modulesRequest(request, DapProtocol.modulesArguments(args));
			case "exceptionInfo": exceptionInfoRequest(request, DapProtocol.threadArguments(args));
			case "continue": continueRequest(request);
			case "next": stepRequest(request, DapProtocol.threadArguments(args), function() return dbg.step(Next));
			case "stepOut": stepRequest(request, DapProtocol.threadArguments(args), function() return dbg.step(Out));
			case "stepIn": stepInRequest(request, DapProtocol.threadArguments(args));
			case "stepInTargets": stepInTargetsRequest(request, DapProtocol.frameArguments(args));
			case "pause": pauseRequest(request);
			case "OnSessionActive":
				isSessionActive = true;
				client.respond(request);
			case "OnSessionInactive":
				isSessionActive = false;
				client.respond(request);
			case command: client.fail(request, 'The debug adapter does not know the request "$command"');
		}
	}

	/** Whether the program runs, or is about to: what it holds cannot be looked at, and it cannot be stepped. **/
	function running():Bool
		return shouldRun || dbg.stoppedThread == null;

	/** A request while nothing is debugged: the program ended, or was launched without debugging. **/
	function withoutDebugger(request:DapRequest, command:String) {
		switch (command) {
			case "threads": client.respond(request, new JsonRecord().records("threads", []));
			case "configurationDone": client.respond(request);
			case "setBreakpoints", "setFunctionBreakpoints", "setDataBreakpoints":
				var requested = new DapArguments(request.arguments).optionalList("breakpoints") ?? [];
				client.respond(request,
					new JsonRecord().records("breakpoints",
					[for (_ in requested) new JsonRecord().bool("verified", false)]));
			case "setExceptionBreakpoints": client.respond(request);
			default: client.fail(request, NOT_DEBUGGING);
		}
	}

	function set_isSessionActive(b:Bool) {
		if (b != isSessionActive) {
			if (breakOnlyActive)
				setBreakPos(b);
		}
		return isSessionActive = b;
	}

	function set_breakOnlyActive(b:Bool) {
		if (b != breakOnlyActive) {
			if (!isSessionActive)
				setBreakPos(!b);
		}
		return breakOnlyActive = b;
	}

	function initializeRequest(request:DapRequest) {
		var columns = [
			moduleColumn("revision", "Revision"),
			moduleColumn("activeRegions", "Active patches"),
			moduleColumn("retiredRegions", "Retired patches"),
			moduleColumn("sourceSnapshots", "Sources")
		];
		var filters = [
			new JsonRecord().text("filter", "all").text("label", "Stop on all exceptions"),
			new JsonRecord().text("filter", "activeOnly").text("label", "Break only active process")
		];
		var capabilities = new JsonRecord();
		for (name in [
			"supportsConfigurationDoneRequest", "supportsFunctionBreakpoints", "supportsConditionalBreakpoints",
			"supportsLogPoints", "supportsEvaluateForHovers", "supportsSetVariable", "supportsDataBreakpoints",
			"supportsExceptionInfoRequest", "supportsBreakpointLocationsRequest", "supportsStepInTargetsRequest",
			"supportsLoadedSourcesRequest", "supportsModulesRequest"
		])
			capabilities.bool(name, true);
		client.respond(request,
			capabilities.records("additionalModuleColumns", columns).records("exceptionBreakpointFilters", filters));
	}

	static function moduleColumn(attribute:String, label:String):JsonRecord
		return new JsonRecord().text("attributeName", attribute).text("label", label).text("type", "number");

	function breakpointLocationsRequest(request:DapRequest, args:BreakpointLocationsArguments) {
		var locations:Array<BreakpointLocation> = [];
		final path = args.source.path;
		if (path != null && HostFiles.exists(path))
			for (file in getLocalFiles(path))
				for (location in dbg.getBreakpointLocations(file, args.line, args.column, args.endLine, args.endColumn))
					if (sourceSnapshotMatches(path, location.sourceHash)
						&& !locations.any(function(existing:BreakpointLocation) return existing.line
						== location.line && existing.column == location.column
						&& existing.endLine == location.endLine && existing.endColumn == location.endColumn))
						locations.push({
							line: location.line,
							column: location.column,
							endLine: location.endLine,
							endColumn: location.endColumn
						});
		client.respond(request,
			new JsonRecord().records("breakpoints",
			[for (location in locations) DapProtocol.locationRecord(location)]));
	}

	function sourceContentHash(path:String):Null<Int>
		return try Module.hashSource(HostFiles.readBytes(path)) catch (_:Exception) null;

	inline function sourceSnapshotMatches(path:String, expectedHash:Int):Bool {
		if (expectedHash == 0) return true;
		var actualHash = sourceContentHash(path);
		return actualHash != null && actualHash == expectedHash;
	}

	inline function staleSourceMessage(path:String):String
		return 'Source differs from the compiled snapshot: $path';

	function launchRequest(request:DapRequest, args:LaunchArguments) {
		var cwd = args.cwd;
		if (cwd == null) {
			client.fail(request, "Set the launch configuration's cwd to the project's directory.");
			return;
		}
		var debugging = args.noDebug != true;
		var port = debugging ? availablePort() : 0;
		var scratch = switch (std.fs.TempDir.create("debug-launch-")) {
			case Ok(directory): directory;
			case Err(error): throw new Exception("Could not create a temporary directory: " + error.describe());
		};
		var planFile = scratch.path.join("launch.json").toString();
		this.scratch = scratch;
		starting = request;
		var command = ["run", "--color=never", "--launch-plan", planFile];
		if (debugging) command = command.concat(["--debug-port", "" + port]);
		command.push("--");
		building = TargetProcess.start(loop, haxeon, command.concat(args.args ?? []), cwd, null,
			{output: function(text, error) output(text, error ? "stderr" : "stdout"),
			closed: function(status) {
				building = null;
				var plan:Null<LaunchPlan> = null;
				if (status.succeeded()) plan = readLaunchPlan(HostFiles.readText(planFile));
				disposeScratch();
				if (plan == null)
					launchFailed(request, "Project build failed (" + status.describe() + "). See the Debug Console.");
				else
					launch(request, plan, debugging, port);
			}
		});
	}

	static function readLaunchPlan(text:String):LaunchPlan {
		var fields = JsonValues.table(JsonValues.parse(text))
			?? throw new Exception("The launch plan is not an object");
		var plan = new DapArguments(fields);
		return {
			command: plan.text("command"),
			arguments: plan.strings("arguments"),
			cwd: plan.text("cwd"),
			program: plan.text("program"),
			classPaths: plan.strings("classPaths"),
			environment: JsonValues.table(JsonValues.get(fields, "environment")) ?? JsonObject.of([])
		};
	}

	function disposeScratch() {
		var directory = scratch;
		scratch = null;
		if (directory != null) directory.dispose();
	}

	function launchFailed(request:DapRequest, message:String) {
		starting = null;
		client.fail(request, message);
		client.event("terminated");
	}

	/** A port of this machine nothing listens on. **/
	static function availablePort():Int {
		var address = new std.net.SocketAddress(std.net.IpAddress.loopback(), 0);
		return switch (std.net.TcpListener.bind(address)) {
			case Ok(listener):
				var bound = listener.localAddress();
				listener.dispose();
				switch (bound) {
					case Ok(address): address.port;
					case Err(_): throw new Exception("Could not allocate a local debug port.");
				}
			case Err(_): throw new Exception("Could not allocate a local debug port.");
		}
	}

	function setExceptionBreakPointsRequest(request:DapRequest, args:SetExceptionBreakpointsArguments) {
		dbg.breakOnThrow = args.filters.indexOf("all") >= 0;
		breakOnlyActive = args.filters.indexOf("activeOnly") >= 0;
		client.respond(request);
	}

	function exceptionInfoRequest(request:DapRequest, args:ThreadArguments) {
		if (args.threadId != dbg.currentThread)
			dbg.setCurrentThread(args.threadId);
		if (!dbg.hasException()) {
			failRequest(request, "Thread is not stopped on an exception");
			return;
		}
		var exception = dbg.getException();
		if (exception == null) {
			var message = "The exception value could not be decoded";
			if (dbg.exceptionDecodeError != null)
				message += ": " + dbg.exceptionDecodeError;
			client.respond(request, exceptionInfo("Unknown exception", message));
			return;
		}
		var typeName = dbg.eval.typeStr(exception.t);
		typeName = typeName.removePrefix("$");
		var message = switch (exception.v) {
			case VString(value, _):
				typeName = "String";
				value;
			default:
				var field = dbg.eval.readField(exception, "message");
				switch (field == null ? null : field.v) {
					case VString(value, _): value;
					default: dbg.eval.valueStr(exception);
				}
		};
		client.respond(request, exceptionInfo(typeName, message));
	}

	function exceptionInfo(typeName:String, message:String):JsonRecord {
		var stackTrace = [for (frame in dbg.getBackTrace()) frame.file + ":" + frame.line].join("\n");
		return new JsonRecord().text("exceptionId", typeName)
			.text("description", message)
			.text("breakMode", "always")
			.record("details", new JsonRecord().text("message", message)
			.text("typeName", typeName)
			.text("fullTypeName", typeName)
			.text("stackTrace", stackTrace));
	}

	function formatDirPath(path:String) {
		path = Paths.addTrailingSlash(Paths.normalize(path));
		// capitalize the drive letter on Windows
		if (isWindows && Paths.isAbsolute(path)) {
			var second = path.indexAfter(path.startIndex());
			path = path.slice(path.startIndex(), second).toUpperCase() + path.slice(second);
		}
		return path;
	}

	function setClassPath(classPath:Array<String>) {
		// make sure the paths have the format we expect
		this.classPath = classPath.map((path) -> formatDirPath(path));
		if (classPath.length > 0) {
			var stdPath = this.classPath[classPath.length - 1];
			this.classPath.insert(classPath.length - 1, stdPath + "/hl/_std/");
		}
		this.classPath.push(""); // for absolute paths
	}

	function attachRequest(request:DapRequest, args:AttachArguments) {
		var cwd = args.cwd == null ? Files.workingDirectory().toString() : HostFiles.absolutePath(args.cwd);
		inline function inProject(path:String) return Paths.isAbsolute(path) ? path : Paths.join([
			cwd,
			path
		]);
		var port = args.port ?? DEFAULT_PORT;
		if (port < 1 || port > 65535) {
			client.fail(request, "Specify a debug port from 1 to 65535.");
			return;
		}
		setProgram(cwd, inProject(args.program ?? "build/host/main.hl"),
			[for (root in args.sourceRoots ?? ["src"]) inProject(root)]);
		starting = request;
		startDebug(port, function(error) {
			if (error == null) {
				started(request);
				return;
			}
			starting = null;
			failRequest(request, error);
			client.event("terminated");
		});
	}

	function setProgram(cwd:String, program:String, classPaths:Array<String>) {
		programPath = program;
		setClassPath(classPaths);
		workspaceDirectory = formatDirPath(cwd);
		_ = std.fs.Files.setWorkingDirectory(workspaceDirectory);
	}

	/** The debugger is connected and the program held: the client sends its breakpoints next. **/
	function started(request:DapRequest) {
		starting = null;
		client.event("initialized");
		moduleEventsReady = true;
		publishModuleEvents();
		client.respond(request);
	}

	function failRequest(request:DapRequest, message:String) {
		errorMessage("ERROR : " + message);
		client.fail(request, message);
	}

	/**
		Translate a classpath-relative file into a workspace-relative (or absolute) path.
		Returns null if not found
	 **/
	function getFilePath(file:String):Null<String> {
		if (HostFiles.exists(workspaceDirectory + file))
			return workspaceDirectory + file;
		for (c in classPath)
			if (HostFiles.exists(c + file))
				return c + file;
		return null;
	}

	static final r_trace = Regex.compile("^([A-Za-z0-9_./]+):([0-9]+): ").unwrap();
	static final r_call = Regex.compile("^Called from [^(]+\\(([A-Za-z0-9_./\\\\:]+) line ([0-9]+)\\)").unwrap();

	/** What the program printed that is not a whole line yet. **/
	var partialLine = "";

	/** Reports what the program printed, a line at a time so that a trace or a stack frame links to its source. **/
	function programOutput(text:String, error:Bool) {
		if (error) {
			output(text, "stderr");
			return;
		}
		var lines = (partialLine + text).split("\r\n").join("\n").split("\n");
		partialLine = lines.pop() ?? "";
		for (line in lines) processLine(line);
		if (partialLine != "") {
			// a program that prints a progress a little at a time shows it after a moment
			var held = partialLine;
			loop.delay(0.2, function() if (partialLine == held) flushOutput());
		}
	}

	function flushOutput() {
		if (partialLine != "") output(partialLine, "stdout");
		partialLine = "";
	}

	function processLine(str:String) {
		var reg = r_trace.find(str) ?? r_call.find(str);
		var file = reg == null ? "" : reg.group(1) ?? "";
		var path = reg == null ? null : getFilePath(file);
		if (reg == null || path == null)
			output(str + "\n", "stdout");
		else
			client.event("output", new JsonRecord().text("category", "stdout")
				.text("output", str + "\n")
				.record("source", new JsonRecord().text("name", file).text("path", path))
				.int("line", NumberText.parseIntPrefix(reg.group(2)))
				.int("column", 1));
	}

	function output(text:String, category:String)
		client.event("output", new JsonRecord().text("category", category).text("output", text));

	function launch(request:DapRequest, plan:LaunchPlan, debugging:Bool, port:Int) {
		setProgram(plan.cwd, plan.program, plan.classPaths);
		var environment = new Map<String, String>();
		for (field in plan.environment) {
			var value = field.value.asText();
			if (value != null)
				environment.set(field.name, value);
			else if (!field.value.match(Null)) {
				launchFailed(request, "The launch plan's environment variable " + field.name + " is not a string");
				return;
			}
		}
		var target:TargetProcess;
		try {
			target = TargetProcess.start(loop, plan.command, plan.arguments, plan.cwd, environment,
				{output: programOutput,
				closed: function(status) {
					DebugTrace.write("adapter", "target_close", new JsonRecord().text("status", status.describe()));
					flushOutput();
					switch (status) {
						case Exited(code): client.event("exited", new JsonRecord().int("exitCode", code));
						case Signaled(signal):
							errorMessage("The program was ended by " + status.describe());
							client.event("exited", new JsonRecord().int("exitCode", 128 + signal));
					}
					stopDebug();
					client.event("terminated");
				}
			});
		} catch (error:Exception) {
			launchFailed(request, error.message);
			return;
		}
		proc = target;
		if (!debugging) {
			starting = null;
			client.respond(request);
			return;
		}
		startDebug(port, function(error) {
			if (error == null)
				started(request);
			else {
				starting = null;
				target.terminate();
				failRequest(request, error);
			}
		});
	}

	/** Connects the debugger to the program at `port` and attaches it; then calls `done`, with a message when it could not. **/
	function startDebug(port:Int, @:escaping done:Null<String>->Void) {
		var debugger:Debugger;
		try debugger = new Debugger(loop, HostFiles.readBytes(programPath)) catch (error:Exception) {
			done("Could not load debug bytecode at " + programPath + ": " + error.message);
			return;
		}
		debugger.onDebugMappingsChanged = function() {
			var invalidated = activeDataBreakpoints;
			activeDataBreakpoints = [];
			retiringDataBreakpoints = retiringDataBreakpoints.concat(invalidated);
			dataBreakpointHandles = new Map();
			dataBreakpointGeneration++;
			if (invalidated.length > 0) loop.delay(0, function() {
				if (attached == null) return;
				for (active in invalidated) {
					dbg.unwatch(active.watch.addr);
					retiringDataBreakpoints.remove(active);
				}
				errorMessage("Data breakpoints were cleared after hot reload; resolve and set them again.");
			});
			if (moduleEventsReady) publishModuleEvents();
		};
		var connectStart = Clock.unixTime();
		var notified = false;
		debugger.connectTries(port, CONNECTION_TIMEOUT, function(connected) {
			if (disconnected) return;
			if (!connected) {
				var reason = proc != null && proc.exited
					? "process has exited" : "no answer after " + (Clock.unixTime() - connectStart).toInt() + "s";
				done("Failed to connect on debug port " + port + " (" + reason + ")");
				return;
			}
			var pid = debugger.processId;
			if (proc != null && pid != proc.pid) {
				debugger.end();
				done("The debug port belongs to a different process");
				return;
			}
			if (proc != null) proc.traced = true;
			if (!debugger.init(new HostApi(pid, debugger.is64))) {
				if (proc != null) proc.traced = false;
				debugger.end();
				done("Failed to attach the debugger to the program" + (HostSystem.isLinux()
					? ". Linux lets a debugger attach only to what it started, unless /proc/sys/kernel/yama/ptrace_scope is 0."
					: "."));
				return;
			}
			attached = debugger;
			shouldRun = false;
			timer = loop.every(0.1, checkAlive);
			loop.watch = watchProgram;
			syncThreads();
			done(null);
		}, function() {
			if (disconnected || (proc != null && proc.exited))
				return false;
			if (!notified && Clock.unixTime() - connectStart > CONNECTION_TIMEOUT * 0.5) {
				notified = true;
				output("Waiting for the program to open debug port " + port + "...\n", "console");
			}
			return true;
		});
	}

	function configurationDoneRequest(request:DapRequest) {
		shouldRun = true;
		client.respond(request);
	}

	/** Goes on with the program when it is to run and waits for its next stop; false while it stays stopped. **/
	function watchProgram(mayWait:Bool):Bool {
		if (attached == null || !running())
			return false;
		shouldRun = false;
		run(mayWait ? WAIT_SECONDS : 0);
		return attached != null && running();
	}

	/** Hears of a program that was killed while it was stopped: only a resume tells of its end. **/
	function checkAlive() {
		if (attached != null && !shouldRun && dbg.stoppedThread != null && !dbg.targetAlive())
			shouldRun = true;
	}

	function stopDebug() {
		if (timer != null) {
			timer.cancel();
			timer = null;
		}
		loop.watch = null;
		var debugger = attached;
		if (debugger == null) return;
		debugger.end();
		attached = null;
		if (proc != null) proc.traced = false;
	}

	function stackStr(f:Debugger.StackInfo) {
		if (f.context != null) {
			var clName = f.context.obj.name.split(".");
			var field = f.context.field;
			for (i in 0...clName.length)
				clName[i] = clName[i].removePrefix("$");
			if (field == "__constructor__")
				field = "new";
			return clName.join(".") + "." + field;
		}
		return f.functionName == null ? "<local function>" : f.functionName;
	}

	function run(wait:Float) {
		if (attached == null)
			return true;
		dbg.customTimeout = wait;
		var ret = false;
		var count = 0;
		while (true) {
			var msg = dbg.run();
			if (msg != Timeout) DebugTrace.write("adapter", "wait_result", new JsonRecord().text("result", '$msg'));
			handleWait(msg);
			switch (msg) {
				case Timeout:
					break;
				case Error, Breakpoint, Exit, Watchbreak, StackOverflow, Interrupted:
					ret = true;
					break;
				case Handled, SingleStep:
					// wait a bit (prevent locking the process until next tick when many events are pending)
					dbg.customTimeout = 0.1;
					// prevent small loop with conditional breakpoint locking the adapter process
					count++;
					if (count > 100) {
						shouldRun = true;
						break;
					}
			}
		}
		if (attached != null)
			dbg.customTimeout = null;
		return ret;
	}

	function syncThreads() {
		var prev = threads.copy();
		threads = new Map();
		for (t in dbg.getThreads()) {
			// skipped stopped thread with no stack (thread allocated for breaking on windows)
			if (t == dbg.currentThread && t != dbg.mainThread && !dbg.hasStack()) {
				continue;
			}
			if (!prev.remove(t)) {
				client.event("thread", new JsonRecord().text("reason", "started").int("threadId", t));
			}
			threads.set(t, true);
		}
		for (t in prev.keys()) {
			client.event("thread", new JsonRecord().text("reason", "exited").int("threadId", t));
		}
	}

	/** What a step or a pause ended with. Nothing to report leaves the program to go on. **/
	function handleResult(msg:Api.WaitResult) {
		handleWait(msg);
		if (msg == Handled)
			shouldRun = true;
	}

	function handleWait(msg:Api.WaitResult) {
		if (msg == Watchbreak && discardStaleDataBreakpoint()) {
			isPause = false;
			return;
		}
		switch (msg) {
			case Breakpoint, Watchbreak:
				var hasException = dbg.hasException();
				if (msg == Breakpoint && !hasException && !isPause && handleLogpoint()) {
					shouldRun = true;
					isPause = false;
					return;
				}
				var exc = dbg.getException();
				var str:Null<String> = null;
				if (exc != null) {
					str = switch (exc.v) {
						case VString(str, _): str;
						default: dbg.eval.valueStr(exc);
					};
				}

				var reason = if (msg == Watchbreak)
					"data breakpoint"
					else if (hasException)
					"exception"
					else if (isPause)
					"paused"
					else "breakpoint";
				var tid = dbg.currentThread;
				syncThreads();
				beforeStop();
				if (!threads.exists(tid) || (tid != dbg.mainThread && !dbg.hasStack())) {
					var fallback = threads.exists(dbg.mainThread) ? dbg.mainThread : {var first = tid;
					for (known in threads.keys()) {
						first = known;
						break;
					}
					first;
					};
					if (fallback != tid) {
						tid = fallback;
						dbg.setCurrentThread(tid);
					}
				}
				if (hasException && exc == null)
					str = "Exception value unavailable";
				sendStopped(reason, tid, str);
			case Error, StackOverflow:
				var error = msg == Error ? "Access Violation" : "Stack Overflow";
				syncThreads();
				beforeStop();
				sendStopped("exception", dbg.currentThread, error);
			case Exit:
				dbg.resume();
				stopDebug();
				// a launched program's end is reported once its output has been
				if (proc == null) client.event("terminated");
			case Handled, Timeout:
			// nothing
			default:
				errorMessage("??? " + msg);
		}
		isPause = false;
	}

	function sendStopped(reason:String, threadId:Int, ?text:String)
		client.event("stopped", new JsonRecord().text("reason", reason)
			.int("threadId", threadId)
			.text("text", text)
			.text("description", text)
			.bool("allThreadsStopped", true));

	function handleLogpoint():Bool {
		if (!dbg.hasStack()) return false;
		var frame = dbg.getStackFrame();
		for (file => points in breakPos) {
			if (!sameSourceFile(file, frame.file)) continue;
			for (point in points)
				if (point.line == frame.line && point.logMessage != null) {
					output(formatLogMessage(point.logMessage) + "\n", "console");
					return true;
				}
		}
		return false;
	}

	function sameSourceFile(first:String, second:String):Bool {
		first = first.split("\\").join("/").toLowerCase();
		second = second.split("\\").join("/").toLowerCase();
		return first == second || first.endsWith("/" + second)
			|| second.endsWith("/" + first);
	}

	function formatLogMessage(message:String):String {
		var output = new StringBuilder();
		var pos = message.startIndex();
		final stop = message.endIndex();
		while (pos.isBefore(stop)) {
			var code = message.codePointAt(pos), next = message.indexAfter(pos);
			if ((code == '{'.code || code == '}'.code) && next.isBefore(stop) && message.codePointAt(next) == code) {
				output.append(message.slice(pos, next));
				pos = message.indexAfter(next);
				continue;
			}
			if (code != '{'.code) {
				output.append(message.slice(pos, next));
				pos = next;
				continue;
			}
			var end = findLogExpressionEnd(message, next);
			if (end == null) {
				output.append(message.slice(pos));
				break;
			}
			var expression = message.slice(next, end).trim();
			if (expression == "")
				output.append("{}");
			else try {
				var value = dbg.getValue(expression);
				output.append(value == null ? "null" : dbg.eval.valueStr(value));
			} catch (e:Exception) {
				output.append("<error: " + e.message + ">");
			}
			pos = message.indexAfter(end);
		}
		return output.toString();
	}

	/** Where the `}` closing the expression that starts at `start` is, or null when none does. */
	function findLogExpressionEnd(message:String, start:std.text.TextIndex):Null<std.text.TextIndex> {
		var depth = 1;
		var quote:Null<Int> = null;
		var escaped = false;
		var next = start;
		final stop = message.endIndex();
		while (next.isBefore(stop)) {
			final pos = next;
			var code = message.codePointAt(pos);
			next = message.indexAfter(pos);
			if (quote != null) {
				if (escaped) escaped = false;
				else if (code == '\\'.code) escaped = true;
				else if (code == quote) quote = null;
				continue;
			}
			if (code == '"'.code || code == '\''.code) {
				quote = code;
				continue;
			}
			if (code == '{'.code) depth++;
			else if (code == '}'.code && --depth == 0) return pos;
		}
		return null;
	}

	function discardStaleDataBreakpoint() {
		var address = dbg.watchBreak;
		if (address == null) return false;
		for (active in retiringDataBreakpoints)
			if (active.handle.address.ptr == address.ptr) {
				dbg.unwatch(active.watch.addr);
				retiringDataBreakpoints.remove(active);
				dbg.resume();
				return true;
			}
		for (active in activeDataBreakpoints) {
			var handle = active.handle;
			if (handle.address.ptr != address.ptr || handle.ownerFrame == null) continue;
			var ownerAlive = dbg.currentThread == handle.ownerThread;
			if (ownerAlive) {
				ownerAlive = false;
				for (frame in dbg.getBackTrace())
					if (frame.ebp == handle.ownerFrame) {
						ownerAlive = true;
						break;
					}
			}
			if (ownerAlive) return false;
			dbg.unwatch(active.watch.addr);
			activeDataBreakpoints.remove(active);
			dbg.resume();
			return true;
		}
		return false;
	}

	function beforeStop() {
		varsValues = new Map();
		frameRefs = new Map();
		frameIds = new Map();
	}

	/** The id of frame `index` of the current thread, the same for the same frame until the next stop. **/
	function frameId(index:Int):Int {
		var key = dbg.currentThread + ":" + index;
		var known = frameIds.get(key);
		if (known != null)
			return known;
		var id = ++UID;
		frameIds.set(key, id);
		frameRefs.set(id, {thread: dbg.currentThread, index: index});
		return id;
	}

	/** Selects the thread and the frame `id` names, or the current thread's innermost frame for no id. **/
	function selectFrame(id:Null<Int>):FrameRef {
		var frame:FrameRef;
		if (id == null)
			frame = {thread: dbg.currentThread, index: 0};
		else
			frame = frameRefs.get(id) ?? throw new Exception("Unknown frame id " + id);
		selectThread(frame.thread);
		dbg.currentStackFrame = frame.index;
		return frame;
	}

	function selectThread(tid:Int) {
		if (tid == dbg.currentThread)
			return;
		if (!threads.exists(tid))
			throw new Exception("Unknown thread " + tid);
		dbg.setCurrentThread(tid);
	}

	/** `file` past as many code points as `prefix` has: `prefix` matched its start in another letter case. */
	static function afterPrefix(file:String, prefix:String):String {
		var at = file.startIndex();
		final end = file.endIndex();
		for (_ in prefix.codePoints())
			if (at.isBefore(end))
				at = file.indexAfter(at);
		return file.slice(at);
	}

	function getLocalFiles(file:String):Array<String> {
		file = file.split("\\").join("/");
		var filePath = file.toLowerCase();
		var matches = [];
		if (filePath.startsWith(workspaceDirectory.toLowerCase()))
			matches.push(afterPrefix(file, workspaceDirectory));
		for (c in classPath)
			if (filePath.startsWith(c.toLowerCase()))
				matches.push(afterPrefix(file, c));
		return matches;
	}

	function setBreakPointsRequest(request:DapRequest, args:SetBreakpointsArguments) {
		var sourcePath = args.source.path ?? "", requested = args.breakpoints ?? [];
		var files = getLocalFiles(sourcePath);
		if (files.length == 0) {
			client.respond(request, breakpointsBody([for (a in requested) {
				line: a.line,
				verified: false,
				message: "Could not resolve file " + sourcePath
			}]));
			return;
		}
		var accepted:Map<String, Array<SourceBreakpoint>> = [for (f in files) f => []];
		for (f => points in accepted)
			breakPos.set(f, points);
		var bps:Array<Breakpoint> = [];
		for (bp in requested) {
			var line = -1;
			var stale = false;
			var found = false;
			for (f => points in accepted) {
				var location = dbg.checkBreakpointLocation(f, bp.line, bp.column);
				if (location != null) {
					line = location.line;
					if (!sourceSnapshotMatches(sourcePath, location.sourceHash)) {
						stale = true;
						continue;
					}
					points.push({line: line, column: bp.column, condition: bp.condition, logMessage: bp.logMessage});
					bps.push({
						line: line,
						column: location.column,
						endLine: location.endLine,
						endColumn: location.endColumn,
						verified: true,
						message: null
					});
					found = true;
					break;
				}
			}
			if (!found)
				bps.push({
					line: bp.line,
					verified: false,
					message: stale ? staleSourceMessage(sourcePath) : "No code found here"
				});
		}
		if (!breakOnlyActive || isSessionActive)
			setBreakPos(true);
		client.respond(request, breakpointsBody(bps));
	}

	static function breakpointsBody(breakpoints:Array<Breakpoint>):JsonRecord
		return new JsonRecord().records("breakpoints",
			[for (breakpoint in breakpoints) DapProtocol.breakpointRecord(breakpoint)]);

	function setBreakPos(active:Bool) {
		if (attached == null)
			return;
		var forcePaused = false;
		if (dbg.stoppedThread == null) {
			// On Linux, ptrace needs to be in ptrace-stop state in order to read/write
			forcePaused = true;
			safe(() -> dbg.pause());
		}
		for (f in breakPos.keys())
			dbg.clearBreakpoints(f);
		if (active) {
			for (f => bps in breakPos) {
				for (bp in bps) {
					var location = dbg.checkBreakpointLocation(f, bp.line, bp.column);
					var path = getFilePath(f);
					if (location != null && path != null && !sourceSnapshotMatches(path, location.sourceHash)) {
						errorMessage(staleSourceMessage(path) + "; breakpoint was not installed.");
						continue;
					}
					dbg.addBreakpoint(f, bp.line, bp.condition, bp.column);
				}
			}
		}
		if (forcePaused)
			shouldRun = true;
	}

	function threadsRequest(request:DapRequest) {
		var threads:Array<JsonRecord> = [];
		if (attached != null) {
			for (t in dbg.getThreads()) {
				if (!this.threads.exists(t)) continue;
				threads.push(new JsonRecord().int("id", t)
					.text("name", t == dbg.mainThread ? "Main thread" : dbg.getThreadName(t)));
			}
		}
		client.respond(request, new JsonRecord().records("threads", threads));
	}

	function stackTraceRequest(request:DapRequest, args:ThreadArguments) {
		selectThread(args.threadId);
		var bt = dbg.getBackTrace();
		var start = args.startFrame == null || args.startFrame < 0 ? 0 : args.startFrame;
		// no levels, or 0 of them, asks for the rest of the stack
		var levels = args.levels == null || args.levels <= 0 ? bt.length : args.levels;
		var count = start >= bt.length ? 0 : levels > bt.length - start ? bt.length - start : levels;
		var frames:Array<StackFrame> = [for (i in 0...count) {
			var f = bt[start + i];
			if (f.file == Debugger.NATIVE_FRAME) {
				{id: frameId(start + i), name: f.file, line: 0, column: 0}
			} else {
				var file = getFilePath(f.file);
				var stale = file != null && !sourceSnapshotMatches(file, f.sourceHash);
				var compiled = dbg.getSourceSnapshot(f.sourceHash);
				var sourceReference = compiled != null && (file == null || stale)
					? allocValue(VCompiledSource(compiled)) : 0;
				{
					id: frameId(start + i),
					name: stackStr(f),
					source: {
						name: Paths.withoutDirectory(f.file),
						path: file == null ? null : (isWindows ? file.split("/").join("\\") : file),
						sourceReference: sourceReference != 0
							? sourceReference : (file == null ? allocValue(VUnkownFile(f.file)) : 0),
						origin: file != null && stale ? staleSourceMessage(file)
							: (file == null && compiled != null ? "compiled source snapshot" : null),
						presentationHint: stale ? "deemphasize" : null
					},
					line: f.line,
					column: f.column,
					endLine: f.endLine,
					endColumn: f.endColumn
				};
			}
		}];
		if (bt.length == 0 && start == 0) {
			frames.push({
				id: frameId(0),
				name: "Empty Stack",
				line: 0,
				column: 0
			});
		}
		client.respond(request, new JsonRecord()
			.records("stackFrames", [for (frame in frames) DapProtocol.stackFrameRecord(frame)])
			.int("totalFrames", bt.length));
	}

	function allocValue(v:VarValue):Int {
		var id = ++UID;
		varsValues.set(id, v);
		return id;
	}

	function allocDataBreakpoint(address:Debugger.Address, ownerThread:Null<Int>, ownerFrame:Null<Pointer>) {
		for (handle in dataBreakpointHandles)
			if (handle.address.ptr == address.ptr && handle.ownerThread == ownerThread
				&& handle.ownerFrame == ownerFrame)
				return handle.id;
		var id = dataBreakpointGeneration + ":" + (++nextDataBreakpointId);
		dataBreakpointHandles.set(id, {id: id, address: address, ownerThread: ownerThread, ownerFrame: ownerFrame});
		return id;
	}

	function scopesRequest(request:DapRequest, args:FrameArguments) {
		var frame = selectFrame(args.frameId);
		var args = dbg.getCurrentVars(true);
		var locals = dbg.getCurrentVars(false);
		var hasThis = args.indexOf("this") >= 0 || locals.indexOf("this") >= 0;
		var scopes:Array<Scope> = [{
			name: "Locals",
			variablesReference: allocValue(VScope(frame)),
			expensive: false,
			namedVariables: args.length + locals.length
		}];
		if (hasThis) {
			try {
				var vthis = dbg.getValue("this");
				var fields = vthis == null ? null : dbg.eval.getFields(vthis);
				if (vthis != null && fields != null)
					scopes.push({
						name: "Members",
						variablesReference: allocValue(VValue(vthis, "this")),
						expensive: false,
						namedVariables: fields.length
					});
			} catch (e:Exception) {
				errorMessage(e.message);
			}
		}
		var cl = dbg.getCurrentClass();
		if (cl != null) {
			try {
				var fields = dbg.getClassStatics(cl);
				for (f in fields.copy()) {
					var v:Null<Value> = null;
					try v = dbg.getValue(cl + "." + f, true) catch (e:Exception) {
						errorMessage(e.message + " (" + cl + "." + f + ")");
						continue;
					}
					if (v == null || v.t.match(HFun(_)))
						fields.remove(f);
				}
				if (fields.length > 0)
					scopes.push({
						name: "Statics",
						variablesReference: allocValue(VStatics(cl)),
						expensive: false,
						namedVariables: fields.length
					});
			} catch (e:Exception) {
				errorMessage(e.message);
			}
		}
		var exception = dbg.getVMExceptionStack();
		if (exception != null)
			scopes.push({
				name: "Exception Stack",
				variablesReference: allocValue(VStack(exception)),
				expensive: false
			});
		client.respond(request,
			new JsonRecord().records("scopes", [for (scope in scopes) DapProtocol.scopeRecord(scope)]));
	}

	function makeVar(name:String, value:Null<Value>, ?evalName:String):Variable {
		if (value == null)
			return {name: name, value: "Unknown variable", variablesReference: 0};
		var tstr = dbg.eval.typeStr(value.t);
		var pstr = switch (value.hint) {
			case HPointer:
				var p = dbg.eval.getPtr(value);
				p == null ? "" : " " + p.toString();
			default: "";
		}
		switch (value.v) {
			case VPointer(_):
				var fields = dbg.eval.getFields(value);
				if (fields != null && fields.length > 0)
					return {
						name: name,
						type: tstr,
						value: tstr + pstr,
						evaluateName: evalName ?? "#" + tstr,
						variablesReference: allocValue(VValue(value, evalName)),
						namedVariables: fields.length
					};
			case VEnum(c, values, _) if (values.length > 0):
				var str = c + "(" + [for (v in values) switch (v.v) {
					case VEnum(c, values, _) if (values.length == 0): c;
					case VPointer(_), VEnum(_, _, _), VArray(_, _, _, _), VMap(_, _, _, _, _), VBytes(_, _, _): "...";
					default: dbg.eval.valueStr(v);
				}].join(", ") + ")";
				return {
					name: name,
					type: tstr,
					value: str + pstr,
					evaluateName: evalName ?? "#" + str,
					variablesReference: allocValue(VValue(value, evalName)),
					namedVariables: values.length
				};
			case VArray(_, len, _, _), VMap(_, len, _, _, _):
				var str = dbg.eval.valueStr(value);
				return {
					name: name,
					type: tstr,
					value: str + pstr,
					evaluateName: evalName ?? "#" + str,
					variablesReference: len == 0 ? 0 : allocValue(VValue(value, evalName)),
					indexedVariables: len
				};
			case VBytes(len, _, _):
				switch (value.hint) {
					case HReadBytes(t, _):
						var str = dbg.eval.valueStr(value);
						return {
							name: name,
							type: dbg.eval.typeStr(t),
							value: str,
							evaluateName: evalName ?? "#" + str,
							variablesReference: 0
						};
					default:
				}
				if (len < 0) {
					var str = dbg.eval.valueStr(value);
					return {
						name: name,
						type: tstr,
						value: str + pstr,
						evaluateName: evalName ?? "#" + str,
						variablesReference: 0
					};
				}
				var str = tstr + ":" + len;
				return {
					name: name,
					type: tstr,
					value: str + pstr,
					evaluateName: evalName ?? "#" + str,
					variablesReference: allocValue(VValue(value, evalName)),
					indexedVariables: (len + 15) >> 4
				};
			case VClosure(f, _, _):
				var str = dbg.eval.funStr(f, value.hint == HPointer);
				return {
					name: name,
					type: tstr,
					value: str + pstr,
					evaluateName: evalName ?? "#" + str,
					variablesReference: allocValue(VValue(value, evalName)),
					indexedVariables: 2
				};
			case VInlined(fields):
				var str = dbg.eval.valueStr(value);
				return {
					name: name,
					type: tstr,
					value: str,
					evaluateName: evalName ?? "#" + str,
					variablesReference: fields.length == 0 ? 0 : allocValue(VValue(value, evalName)),
					namedVariables: fields.length
				};
			case VMapPair(_, _):
				var str = dbg.eval.valueStr(value);
				return {
					name: name,
					type: tstr,
					value: str + pstr,
					evaluateName: evalName ?? "#" + str,
					variablesReference: allocValue(VValue(value, evalName)),
					namedVariables: 2
				};
			case VString(_, _):
				if (value.hint == HNone)
					value.hint = HNoEscape;
			default:
		}
		var str = dbg.eval.valueStr(value);
		return {name: name, type: tstr, value: str + pstr, evaluateName: evalName ?? "#" + str, variablesReference: 0};
	}

	function variablesRequest(request:DapRequest, args:VariablesArguments) {
		var vref = varsValues.get(args.variablesReference) ?? throw new Exception("Unknown variables reference");
		var vars:Array<Variable> = [];
		switch (vref) {
			case VScope(frame):
				selectThread(frame.thread);
				dbg.currentStackFrame = frame.index;
				var vnames = dbg.getCurrentVars(true).concat(dbg.getCurrentVars(false));
				for (v in vnames) {
					try {
						var value = dbg.getValue(v);
						if (v == "$ret") v = "(return)";
						vars.push(makeVar(v, value, v));
					} catch (e:Exception) {
						vars.push({
							name: v,
							value: e.message,
							variablesReference: 0
						});
					}
				}
			case VValue(v, evalName), VObjFields(v, _, evalName):
				switch (v.v) {
					case VPointer(_):

						var fields:Array<String>;
						switch ([vref, v.t]) {
							case [VObjFields(_, p, _), _]:
								fields = [for (f in p.fields) if (f.name != "") f.name];
							case [_, HObj(o)]:
								var p = o.tsuper;
								while (p != null)
									switch (p) {
										case HObj(o):
											if (o.fields.length > 0)
												vars.unshift({
													name: o.name,
													type: "",
													value: "",
													variablesReference: allocValue(VObjFields(v, o, evalName))
												});
											p = o.tsuper;
										default:
											break;
									}
								fields = [for (f in o.fields) if (f.name != "") f.name];
							default:
								fields = dbg.eval.getFields(v) ?? [];
						}

						for (f in fields) {
							try {
								var value = dbg.eval.readField(v, f);
								vars.push(makeVar(f, value, evalName == null ? null : evalName + "." + f));
							} catch (e:Exception) {
								vars.push({
									name: f,
									value: e.message,
									variablesReference: 0
								});
							}
						}
					case VArray(_, len, get, _):
						var start = args.start == null ? 0 : args.start;
						var count = args.count == null ? len - start : args.count;
						for (i in start...start + count) {
							try {
								var value = get(i);
								vars.push(makeVar("" + i, value, evalName == null ? null : evalName + "[" + i + "]"));
							} catch (e:Exception) {
								vars.push({
									name: "" + i,
									value: e.message,
									variablesReference: 0
								});
							}
						}
					case VBytes(len, read, _):
						var max = (len + 15) >> 4;
						var start = args.start == null ? 0 : args.start;
						var count = args.count == null ? max - start : args.count;

						for (i in start...start + count) {
							var p = i * 16;
							var size = p + 16 > len ? len - p : 16;
							var b = std.bytes.Bytes.alloc(size);
							for (k in 0...size)
								b.set(k, read(p + k));
							vars.push({name: "" + p, value: "0x" + b.toHex().toUpperCase(), variablesReference: 0});
						}
					case VEnum(_, values, _):
						for (i in 0...values.length)
							try {
								var value = values[i];
								vars.push(makeVar("" + i, value, evalName == null ? null : evalName + ".$" + i));
							} catch (e:Exception) {
								vars.push({
									name: "" + i,
									value: e.message,
									variablesReference: 0
								});
							}
					case VMap(tkey, len, getKey, getValue, _):
						var start = args.start == null ? 0 : args.start;
						var count = args.count == null ? len - start : args.count;
						if (len > 0) getKey(len - 1); // fetch all
						for (i in start...start + count) {
							try {
								var key = getKey(i);
								var value = getValue(i);
								if (tkey == HDyn) {
									vars.push(makeVar("" + i, new Value(VMapPair(key, value), tkey),
										evalName == null ? null : evalName + ".$" + i));
								} else
									vars.push(makeVar(dbg.eval.valueStr(key), value,
										evalName == null ? null : evalName + ".$" + i + ".$value"));
							} catch (e:Exception) {
								vars.push({
									name: "" + i,
									value: e.message,
									variablesReference: 0
								});
							}
						}
					case VMapPair(key, value):
						vars.push(makeVar("key", key, evalName == null ? null : evalName + ".$key"));
						vars.push(makeVar("value", value, evalName == null ? null : evalName + ".$value"));
					case VClosure(_, context, _):
						if (context != null)
							switch (context.t) {
								case HEnum(e) if ((e.name ?? "").startsWith("$")):
									vars.push({
										name: "Context",
										value: "",
										variablesReference: allocValue(VValue(context, ""))
									});
								default:
									vars.push(makeVar("Context", context));
							}
						var stack = dbg.getClosureStack(v.v);
						if (stack.length > 0)
							vars.push({
								name: "Stack",
								value: "",
								variablesReference: allocValue(VStack(stack))
							});
					case VInlined(fields):
						for (f in fields)
							try {
								var value = dbg.eval.readField(v, f.name);
								vars.push(makeVar(f.name, value, evalName == null ? null : evalName + "." + f.name));
							} catch (e:Exception) {
								vars.push({
									name: f.name,
									value: e.message,
									variablesReference: 0
								});
							}
					default:
						vars.push({
							name: "TODO",
							value: dbg.eval.typeStr(v.t),
							variablesReference: 0
						});
				}
			case VStatics(cl):
				for (f in dbg.getClassStatics(cl)) {
					var v = dbg.getValue(cl + "." + f, true);
					if (v == null || v.t.match(HFun(_))) continue;
					vars.push(makeVar(f, v, cl + "." + f));
				}
			case VStack(stack):
				for (i in 0...stack.length) {
					var st = stack[i];
					vars.push({
						name: "" + i,
						value: stackStr(st) + " (" + getFilePath(st.file) + ":" + st.line + ")",
						variablesReference: 0
					});
				}
			case VUnkownFile(_), VCompiledSource(_):
				throw new Exception("assert");
		}
		client.respond(request,
			new JsonRecord().records("variables", [for (variable in vars) DapProtocol.variableRecord(variable)]));
	}

	function pauseRequest(request:DapRequest) {
		client.respond(request);
		if (shouldRun && dbg.stoppedThread != null) {
			// asked to stop before the resume that was due: it stays where it is
			shouldRun = false;
			syncThreads();
			beforeStop();
			var tid = dbg.currentThread;
			// before its first run the program is stopped in a thread that is none of its own
			if (!threads.exists(tid))
				for (known in threads.keys()) {
					tid = known;
					dbg.setCurrentThread(known);
					break;
				}
			sendStopped("paused", tid);
			return;
		}
		if (dbg.stoppedThread != null) {
			// already paused, stop all threads
			for (tid in threads.keys())
				if (tid != dbg.currentThread)
					client.event("stopped",
						new JsonRecord().text("reason", "paused").int("threadId", tid).bool("allThreadsStopped",
						false));
			return;
		}
		isPause = true;
		safe(() -> handleResult(dbg.pause()));
	}

	/** Ends a launched program, or lets one it attached to go on, and then the adapter. **/
	function disconnectRequest(request:DapRequest) {
		shutdown();
		client.respond(request);
	}

	function shutdown() {
		disconnected = true;
		if (building != null) building.terminate();
		disposeScratch();
		var request = starting;
		starting = null;
		if (request != null) client.fail(request, "cancelled");
		// a program attached to goes on without this debugger
		if (attached != null && proc == null) safe(() -> dbg.release());
		stopDebug();
		if (proc != null) proc.abandon();
		loop.stop();
	}

	function safe(f:Void->Void) {
		try {
			f();
		} catch (e:Exception) {
			errorMessage("***** ERRROR ***** " + e + std.StackTrace.format(std.StackTrace.exceptionStack()));
		}
	}

	function stepRequest(request:DapRequest, args:ThreadArguments, step:Void->WaitResult) {
		selectThread(args.threadId);
		client.respond(request);
		safe(() -> handleResult(step()));
	}

	function stepInRequest(request:DapRequest, args:ThreadArguments) {
		final targetPos = args.targetId == null ? null : stepInTargetIds.get(args.targetId);
		stepInTargetIds = [];
		stepRequest(request, args,
			function() return targetPos == null ? dbg.step(Into) : dbg.stepIntoTarget(targetPos));
	}

	function continueRequest(request:DapRequest) {
		client.respond(request, new JsonRecord().bool("allThreadsContinued", true));
		// resumed by the loop's watch, right after this
		shouldRun = true;
	}

	function sourceRequest(request:DapRequest, args:SourceArguments) {
		switch (varsValues.get(args.sourceReference)) {
			case VCompiledSource(content):
				client.respond(request,
					new JsonRecord().text("content", content.toString()).text("mimeType", "text/x-haxe"));
			case VUnkownFile(file):
				client.respond(request, new JsonRecord().text("content", "Unknown file " + file));
			default:
				throw new Exception("assert");
		}
	}

	function loadedSourcesRequest(request:DapRequest) {
		var sources:Array<Source> = [];
		for (source in dbg.getLoadedSourceSnapshots()) {
			var file = getFilePath(source.path),
				stale = file != null && !sourceSnapshotMatches(file, source.sourceHash);
			sources.push({
				name: Paths.withoutDirectory(source.path),
				path: file == null ? null : (isWindows ? file.split("/").join("\\") : file),
				sourceReference: file != null && !stale ? 0 : allocValue(VCompiledSource(source.content)),
				origin: file == null ? "compiled source snapshot" : (stale ? staleSourceMessage(file) : null),
				presentationHint: stale ? "deemphasize" : null
			});
		}
		client.respond(request,
			new JsonRecord().records("sources", [for (source in sources) DapProtocol.sourceRecord(source)]));
	}

	function dapModules():Array<DebugModule> {
		var result:Array<DebugModule> = [], index = 0;
		for (info in dbg.getModules()) {
			var primary = index++ == 0;
			result.push({
				id: info.id,
				name: primary ? Paths.withoutDirectory(programPath) : "HashLink module " + info.id,
				path: primary ? programPath : null,
				isOptimized: false,
				isUserCode: true,
				version: '${info.revision}',
				symbolStatus: info.sourceSnapshots > 0
					? "Debug symbols and compiled sources loaded" : "Debug symbols loaded",
				addressRange: info.addressRange,
				revision: info.revision,
				activeRegions: info.activeRegions,
				retiredRegions: info.retiredRegions,
				sourceSnapshots: info.sourceSnapshots
			});
		}
		return result;
	}

	function publishModuleEvents():Void {
		var next:Map<String, String> = [];
		for (item in dapModules()) {
			var id = item.id,
				state = item.version + ":" + item.activeRegions + ":" + item.retiredRegions + ":"
					+ item.sourceSnapshots;
			next.set(id, state);
			var previous = reportedModuleStates.get(id);
			if (previous == null) moduleEvent("new", DapProtocol.moduleRecord(item));
			else if (previous != state) moduleEvent("changed", DapProtocol.moduleRecord(item));
		}
		for (id in reportedModuleStates.keys())
			if (!next.exists(id))
				moduleEvent("removed", new JsonRecord().text("id", id).text("name", "HashLink module " + id));
		reportedModuleStates = next;
	}

	function moduleEvent(reason:String, module:JsonRecord):Void
		client.event("module", new JsonRecord().text("reason", reason).record("module", module));

	function modulesRequest(request:DapRequest, args:ModulesArguments) {
		var all = dapModules(), start = args.startModule == null ? 0 : args.startModule;
		if (start < 0) start = 0;
		if (start > all.length) start = all.length;
		var count = args.moduleCount == null || args.moduleCount == 0 ? all.length - start : args.moduleCount;
		if (count < 0) count = 0;
		var end = start + count > all.length ? all.length : start + count;
		client.respond(request, new JsonRecord()
			.records("modules", [for (module in all.slice(start, end)) DapProtocol.moduleRecord(module)])
			.int("totalModules", all.length));
	}

	static var KEYWORDS = [for (k in [
		// ref: haxe/src/core/ast.ml/s_keyword, without null/true/false/this
		"function", "class", "static", "var", "if", "else", "while", "do", "for", "break", "return", "continue",
		"extends", "implements", "import", "switch", "case", "default",
		"private", "public", "try", "catch", "new", "throw", "extern", "enum", "in", "interface", "untyped", "cast",
		"override", "typedef", "dynamic", "package", "inline",
		"using", "abstract", "macro", "final", "operator", "overload",
		]) k => true];

	function evaluateRequest(request:DapRequest, args:EvaluateArguments) {
		var body:Null<JsonRecord> = null;
		try {
			selectFrame(args.frameId);
			// ?ident => hover on optional param (most likely)
			if (Regex.compile("^\\?[A-Za-z0-9_]+$").unwrap().isMatch(args.expression))
				args.expression = args.expression.removePrefix("?");
			if (KEYWORDS.exists(args.expression)) {
				// Do nothing
			} else if (args.expression.startsWith("@")) {
				// Advanced commands based on address
				var command = args.expression.removePrefix("@");
				switch (command.isEmpty() ? 0 : command.codePointAt(command.startIndex())) {
					case ':'.code:
					// skip metadata hover, such as @:privateAccess
					case 'd'.code:
						// @d + ptr: try to evaluate pointer as Dynamic value
						var p = new Pointer(Value.parseInt64(command.removePrefix("d")));
						var value = dbg.eval.convertVal(p, HDyn);
						value.hint = HPointer;
						body = evaluateBody(makeVar("", value));
					case 'f'.code:
						// @f + ptr: try to evaluate pointer as FunRepr
						var p = new Pointer(Value.parseInt64(command.removePrefix("f")));
						var index = dbg.functionFromAddr(p);
						body = new JsonRecord()
							.text("result", dbg.eval.funStr(index == null ? FUnknown(p) : FIndex(index, p), true))
							.int("variablesReference", 0);
					default:
				}
			} else if (args.expression.startsWith("#")) {
				// Fake evalName for Copy value request
				body = new JsonRecord().text("result", args.expression.removePrefix("#")).int("variablesReference", 0);
			} else {
				var value = dbg.getValue(args.expression)
					?? throw new Exception("There is nothing to evaluate here");
				if (value.v.match(VUndef))
					throw new Exception("No value: a null access, or an index out of bounds");
				var ext = Value.extractHint(args.expression);
				body = evaluateBody(makeVar(ext.expr, value, ext.expr));
			}
		} catch (e:Exception) {
			// no `failRequest`: a watch or a hover that cannot be evaluated is no error of the adapter's to print
			client.fail(request, e.message);
			return;
		}
		if (body == null)
			client.fail(request, "Not an expression: " + args.expression);
		else
			client.respond(request, body);
	}

	static function evaluateBody(variable:Variable):JsonRecord
		return new JsonRecord().text("result", variable.value)
			.text("type", variable.type)
			.int("variablesReference", variable.variablesReference)
			.int("namedVariables", variable.namedVariables)
			.int("indexedVariables", variable.indexedVariables);

	function setVariableRequest(request:DapRequest, args:SetVariableArguments) {
		try {
			var value = switch (varsValues.get(args.variablesReference)) {
				case VScope(frame):
					// a local can be kept in a register as well as in memory
					selectThread(frame.thread);
					dbg.currentStackFrame = frame.index;
					dbg.setValue(args.name, args.value);
				default:
					var ptr = getVarAddress(args.variablesReference, args.name);
					if (ptr == null) throw new Exception("Can't get address for " + args.name);
					var value = dbg.eval.eval(args.value);
					value == null ? null : dbg.eval.setPtr(ptr, value);
			}
			if (value == null) throw new Exception("Can't evaluate " + args.value);
			client.respond(request, DapProtocol.variableRecord(makeVar(args.name, value)));
		} catch (e:Exception) {
			failRequest(request, e.message);
		}
	}

	function setFunctionBreakPointsRequest(request:DapRequest, args:SetFunctionBreakpointsArguments) {
		var forcePaused = dbg.stoppedThread == null;
		if (forcePaused) safe(() -> dbg.pause());
		dbg.clearFunctionBreakpoints();
		var breakpoints:Array<Breakpoint> = [];
		for (requested in args.breakpoints) {
			var result = dbg.addFunctionBreakpoint(requested.name, requested.condition);
			breakpoints.push({verified: result.verified, message: result.message});
		}
		client.respond(request, breakpointsBody(breakpoints));
		if (forcePaused) shouldRun = true;
	}

	function setDataBreakpointsRequest(request:DapRequest, args:SetDataBreakpointsArguments) {
		var current = activeDataBreakpoints.copy();
		var results:Array<Breakpoint> = [];
		for (a in args.breakpoints) {
			if (a.dataId == null) {
				results.push({verified: false, message: "Missing data breakpoint identifier"});
				continue;
			}
			var handle = dataBreakpointHandles.get(a.dataId);
			if (handle == null) {
				results.push({verified: false, message: "Data breakpoint identifier is no longer valid"});
				continue;
			}
			var alreadyActive = false;
			for (active in current) {
				if (active.handle.id == handle.id) {
					current.remove(active);
					alreadyActive = true;
					break;
				}
			}
			if (alreadyActive) {
				results.push({verified: true});
				continue;
			}
			try {
				var watch = dbg.watch(handle.address);
				activeDataBreakpoints.push({handle: handle, watch: watch});
				results.push({verified: true});
			} catch (e:Exception) {
				errorMessage(e.message);
				results.push({verified: false, message: e.message});
			}
		}
		for (active in current) {
			activeDataBreakpoints.remove(active);
			dbg.unwatch(active.watch.addr);
		}
		client.respond(request, breakpointsBody(results));
	}

	function getVarAddress(varRef:Int, name:String):Null<Debugger.Address> {
		var ref = varsValues.get(varRef);
		if (ref == null)
			return null;
		var addr = switch (ref) {
			case VScope(frame):
				selectThread(frame.thread);
				dbg.currentStackFrame = frame.index;
				return dbg.getRef(name);
			case VValue(v, _) | VObjFields(v, _, _):
				if (v.v.match(VArray(_, _, _, _)))
					dbg.eval.readArrayAddress(v, NumberText.parseIntPrefix(name) ?? -1);
				else
					dbg.eval.readFieldAddress(v, name);
			case VStatics(cl):
				var value = dbg.getValue(cl, true);
				if (value == null) return null;
				dbg.eval.readFieldAddress(value, name);
			default:
				return null;
		}
		return switch (addr) {
			case AAddr(ptr, t): {ptr: ptr, t: t};
			default: null;
		};
	}

	function dataBreakpointInfoRequest(request:DapRequest, args:DataBreakpointInfoArguments) {
		var body:Null<JsonRecord> = null;
		try {
			var ptr = getVarAddress(args.variablesReference ?? 0, args.name);
			if (ptr != null) {
				var ownerThread:Null<Int> = null;
				var ownerFrame:Null<Pointer> = null;
				var desc = switch (varsValues.get(args.variablesReference ?? 0)) {
					case VScope(frame):
						ownerThread = dbg.currentThread;
						ownerFrame = dbg.getStackFrame(frame.index).ebp;
						"local " + args.name;
					case VValue(v, _) if (v.v.match(VArray(_, _, _, _))): "[" + args.name + "]";
					default: "field " + args.name;
				}
				body = new JsonRecord().text("dataId", allocDataBreakpoint(ptr, ownerThread, ownerFrame))
					.text("description", "Write " + desc + ":" + ptr.ptr.toString())
					.texts("accessTypes", ["write"]);
			}
		} catch (e:Exception) {
			// no "dataId": the data cannot be watched
			body = new JsonRecord().text("description", e.message);
		}
		client.respond(request, body);
	}

	function stepInTargetsRequest(request:DapRequest, args:FrameArguments) {
		var frame = selectFrame(args.frameId);
		stepInTargetIds = [];
		var targets:Array<StepInTarget> = [];
		for (target in dbg.getStepInTargets(frame.index)) {
			var id = nextStepInTargetId++;
			stepInTargetIds.set(id, target.pos);
			targets.push({id: id, label: target.label});
		}
		client.respond(request,
			new JsonRecord().records("targets", [for (target in targets) DapProtocol.stepInTargetRecord(target)]));
	}

	function errorMessage(msg:String) {
		output(msg + "\n", "stderr");
	}
}
