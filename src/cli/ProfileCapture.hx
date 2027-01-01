package cli;

import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.core.JsonText;
import compiler.core.Paths;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.ProcessStatus;
import runtime.DynamicAccess;
import runtime.NumberText;
import runtime.SystemRandom;
import std.fs.Files;
import std.net.IpAddress;
import std.net.SocketAddress;
import std.net.TcpListener;
import std.process.Child;
import std.process.ShellQuote;
import std.regex.Regex;
import std.time.Clock;
import std.time.DateTime;

/** How a profiled run records: when recording starts, when it stops, and what part of the capture is exported. */
typedef ProfileControls = {
	/** "launch" records from the program's start; "manual" opens the session paused until the program starts it. */
	final start:String;

	/** Seconds of recording after which the session stops; 0 for no limit. */
	final durationSeconds:Int;

	/** Capture size in MiB at which the session stops; 0 for no limit. */
	final maxSizeMiB:Int;

	/** The exported part of the capture, `START:END` in seconds since the recorder connected (either side optional). */
	final window:Null<String>;

	/** Calls shorter than this many microseconds are dropped (0 keeps every call); null takes the project's `instrument.minCallMicros`. */
	final minCallMicros:Null<Float>;
}

/**
	One profiled run of a program: the program waits on a diagnostics port, `hlprof-live` records its samples, spans and
	counters as an HLPC capture, and the finished capture is also exported as a Perfetto trace next to it.
 **/
class ProfileCapture {
	/**
		hlprof-live's exit status when the profiling session ended without its final frame, because the program died or
		disconnected: the capture is written and readable, but partial.
	 **/
	public static inline final TRUNCATED_STATUS = 3;

	public final capture:String;
	public final port:Int;

	/** Whether the recorder started by startRecorder left a partial capture; set by finishRecorder. */
	public var truncated:Bool = false;

	final profiler:String;
	final processName:String;
	final sources:Array<String>;
	final directory:String;
	final name:String;
	final revisions:Array<String> = [];
	var recorder:Null<Child>;

	public function new(profiler:String, capture:String, processName:String, sources:Array<String>) {
		this.profiler = profiler;
		this.capture = capture;
		this.processName = processName;
		this.sources = sources;
		directory = Paths.directory(capture);
		name = Paths.withoutExtension(Paths.withoutDirectory(capture));
		port = allocatePort();
		Files.createDirectory(directory).unwrap();
		// capture.json describes one capture, so a directory holds one capture; recording the same path again replaces it.
		var manifest = Paths.join([directory, "capture.json"]);
		if (HostFiles.exists(manifest)) {
			var artifacts:Dynamic = DynamicAccess.field(DynamicJson.parse(HostFiles.readText(manifest)), "artifacts");
			if (artifacts == null || DynamicAccess.field(artifacts, "profile") != Paths.withoutDirectory(capture))
				throw new InternalError('Capture directory $directory already holds another capture; choose an empty directory');
		}
	}

	/** A capture stops at this size unless the run asks for another limit: larger traces are slow to load in Perfetto. */
	public static inline final DEFAULT_MAX_SIZE_MIB = 4096;

	/** The recording controls of this run's captures, set from the command line. */
	public static var controls:ProfileControls = {
		start: "launch",
		durationSeconds: 0,
		maxSizeMiB: DEFAULT_MAX_SIZE_MIB,
		window: null,
		minCallMicros: null
	};

	/** The run's minimum call duration in microseconds, resolved from the controls and the project. */
	public static var minCallMicros:Float = project.PackageManifest.InstrumentManifest.DEFAULT_MIN_CALL_MICROS;

	/** HL_PROF_BOUNDARY for an instrumented run: which boundary hooks the runtime installs (see prof_boundary.c). */
	public static function boundaryConfiguration(instrument:project.PackageManifest.InstrumentManifest):String {
		var parts = [
			'imports=${instrument.boundaryImports}',
			'dxgi=${instrument.dxgi ? 1 : 0}',
			'd3d11=${instrument.d3d11 ? 1 : 0}',
			'vulkan=${instrument.vulkan ? 1 : 0}'
		];
		if (instrument.boundaryExtra.length > 0)
			parts.push('extra=${instrument.boundaryExtra.join(",")}');
		return parts.join(";");
	}

	/** Instrumentation: every call of the instrumented build, Haxe and native, as a slice. */
	public static function defaultSources():Array<String>
		return ["instrument"];

	/** Parses a comma list of profiling sources: instrument, sampling, alloc. */
	public static function parseSources(list:String):Array<String> {
		var sources = [];
		for (source in list.split(",")) {
			source = source.trim();
			if (source != "instrument" && source != "sampling" && source != "alloc")
				throw new InternalError('Unknown profiling source "$source" (expected instrument, sampling or alloc)');
			if (sources.indexOf(source) < 0)
				sources.push(source);
		}
		return sources;
	}

	/** Parses `--profile-start`: "launch" or "manual". */
	public static function parseStart(value:String):String {
		if (value != "launch" && value != "manual")
			throw new InternalError('Option "--profile-start" must be "launch" or "manual"');
		return value;
	}

	/** Parses `--profile-min-call`: microseconds, at least 0. */
	public static function parseMinCall(value:String):Float {
		var parsed = number(value);
		if (parsed == null || parsed > 4000000)
			throw new InternalError('Option "--profile-min-call" takes microseconds from 0 to 4000000, not "$value"');
		return parsed;
	}

	/** Parses `--profile-window`: `START:END` in seconds, either side optional. */
	public static function parseWindow(value:String):String {
		windowArguments(value);
		return value;
	}

	/** A plain non-negative decimal number, all of value (so "1ms" is refused, not read as 1); null otherwise. */
	static function number(value:String):Null<Float> {
		var text = value.trim();
		return Regex.compile("^([0-9]+(\\.[0-9]*)?|\\.[0-9]+)$").unwrap().isMatch(text)
			? NumberText.parseFloat(text) : null;
	}

	/** The exporter's arguments for a window, in milliseconds. */
	static function windowArguments(window:Null<String>):Array<String> {
		if (window == null)
			return [];
		var parts = window.split(":");
		if (parts.length != 2)
			throw new InternalError('Option "--profile-window" takes START:END in seconds');
		var arguments = [], bounds:Array<Null<Float>> = [null, null];
		for (index in 0...2) {
			if (parts[index].trim() == "")
				continue;
			var seconds = number(parts[index]);
			if (seconds == null)
				throw new InternalError('Option "--profile-window" takes START:END in seconds, not "$window"');
			bounds[index] = seconds;
			arguments.push(index == 0 ? "--start-ms" : "--end-ms");
			arguments.push('${Math.round(seconds * 1000)}');
		}
		var start = bounds[0], end = bounds[1];
		if (start != null && end != null && start >= end)
			throw new InternalError('Option "--profile-window" needs START before END, not "$window"');
		return arguments;
	}

	/** The current UTC time as `YYYYMMDD-HHMMSS`, to name what a run writes. */
	public static function timestamp():String {
		var iso = DateTime.now().toIso().replace("-", "").replace(":", "").replace("T", "-");
		return iso.splitOnce(".")?.before ?? iso.removeSuffix("Z");
	}

	/** A new capture directory under root, named by its start time. */
	public static function nextCapture(root:String):String {
		var stamp = timestamp(),
			directory = Paths.join([root, 'profile-$stamp']),
			suffix = 2;
		while (HostFiles.exists(directory))
			directory = Paths.join([root, 'profile-$stamp-${suffix++}']);
		return Paths.join([directory, "profile.hlpc"]);
	}

	/** HashLink arguments that hold the program before its entry point until the recorder attaches. */
	public function runtimeArguments():Array<String>
		return ["--diagnostics", '$port', "--diagnostics-wait"];

	public function recorderArguments():Array<String> {
		var arguments = ["--connect-timeout", "15", "--sources", sources.join(","), "--rate", "1000"];
		if (sources.indexOf("alloc") >= 0)
			arguments = arguments.concat(["--alloc-interval", "65536"]);
		if (controls.start == "manual")
			arguments.push("--paused");
		if (controls.durationSeconds > 0)
			arguments = arguments.concat(["--duration", '${controls.durationSeconds}']);
		if (controls.maxSizeMiB > 0)
			arguments = arguments.concat(["--max-size", '${controls.maxSizeMiB}']);
		if (sources.indexOf("instrument") >= 0 && minCallMicros > 0)
			arguments = arguments.concat(["--min-call-us", '$minCallMicros']);
		return arguments.concat(["--interval", "2000", "--output", capture, '$port']);
	}

	/** Copies the bytecode the program is launched with into the capture. Call it before the launch, while the file is that build. */
	public function keepBytecode(bytecode:String):Void
		HostFiles.copy(bytecode, Paths.join([directory, '$name.hl']));

	/** Copies a later build that a live run patched or reloaded into, so each revision's code is kept with the capture. */
	public function keepRevision(bytecode:String):Void {
		var revision = '$name.r${revisions.length + 2}.hl';
		HostFiles.copy(bytecode, Paths.join([directory, revision]));
		revisions.push(revision);
	}

	/** Starts the recorder with its console output in recorder.log, for callers that do not show it. */
	public function startRecorder():Void
		recorder = startLogged([profiler].concat(recorderArguments()), recorderLog());

	/** Starts arguments with their console output in log, so no pipe can fill and stall them. */
	static function startLogged(arguments:Array<String>, log:String):Child
		return HostSystem.isWindows() ? ProcessStatus.start(arguments.map(ShellQuote.windows)
			.join(" ") + " > " + ShellQuote.windows(log) + " 2>&1") : ProcessStatus.start("/bin/sh", [
				"-c",
				"exec " + arguments.map(ShellQuote.posix).join(" ") + " > " + ShellQuote.posix(log) + " 2>&1"
			]);

	/** Waits up to seconds for process to exit, then stops it; returns its exit status, or null when it was stopped. */
	static function waitOrStop(process:Child, seconds:Float):Null<Int> {
		var deadline = Clock.unixTime() + seconds, status:Null<Int> = null, pause = 0.001;
		// Most exports of a short run take a few milliseconds, and a long one should not be polled that often.
		while ((status = ProcessStatus.poll(process)) == null && Clock.unixTime() < deadline) {
			Clock.sleep(pause);
			pause = Math.min(pause * 2, 0.025);
		}
		if (status == null) {
			// On Windows the process runs under cmd.exe, so the whole tree must be stopped.
			if (HostSystem.isWindows()) {
				_ = ProcessRunner.capture("taskkill", ["/T", "/F", "/PID", '${process.pid}']);
			} else
				process.kill();
			ProcessStatus.wait(process);
		}
		process.close();
		return status;
	}

	public function recorderLog():String
		return Paths.join([directory, "recorder.log"]);

	/**
		The exit status of a recorder started by startRecorder that has already failed, or null while it runs or after it
		wrote a capture, complete or partial: a partial one means the program is gone or no longer profiled, so nothing
		holds it.
	 **/
	public function recorderFailure():Null<Int> {
		var status = recorder == null ? null : ProcessStatus.poll(recorder);
		return status == null || status == 0 || status == TRUNCATED_STATUS ? null : status;
	}

	/**
		Waits for the recorder started by startRecorder to finalize the capture after the program exits, then exports it.
		Returns the Perfetto trace, or null when the capture could not be finalized or exported. A partial capture is
		exported too, with a warning.
	 **/
	public function finishRecorder():Null<String> {
		var recorder = this.recorder;
		if (recorder == null)
			return null;
		this.recorder = null;
		var status = waitOrStop(recorder, 15.0);
		truncated = status == TRUNCATED_STATUS;
		if (status != 0 && !truncated) {
			Console.writeError('haxeon: profiler capture did not finalize cleanly (status $status); see ${recorderLog()}\n');
			return null;
		}
		var trace = complete();
		if (truncated)
			warnTruncated();
		return trace;
	}

	/** Says on stderr that the capture holds only what reached the recorder, and where it is. */
	public function warnTruncated():Void {
		Console.writeError('haxeon: warning: the profiler capture is truncated: the program ended or disconnected before its profiling session did. '
			+ 'The partial capture is $capture\n');
		Console.flushError();
	}

	/** An export taking longer than this is stopped: a 4 GiB capture exports in a few minutes. */
	static inline final EXPORT_SECONDS = 20 * 60;

	/** Exports the finished capture for Perfetto and writes the capture manifest. Returns the trace, or null on failure. */
	public function complete():Null<String> {
		var trace = Paths.join([directory, '$name.pftrace']),
			log = Paths.join([directory, "export.log"]);
		var status = waitOrStop(startLogged([profiler, "export", "--format", "pftrace", "--process-name",
			processName].concat(windowArguments(controls.window))
			.concat([
				"--output",
				trace,
				capture
			]),
			log),
			EXPORT_SECONDS);
		var errors = status == null ? 'stopped after ${EXPORT_SECONDS} s' : HostFiles.exists(log)
			? HostFiles.readText(log) : "";
		var manifest = JsonText.writer("  ").beginObject();
		manifest.name("schemaVersion").int(1).name("kind").string("haxeon.capture").name("artifacts").beginObject();
		manifest.name("bytecode").string('$name.hl').name("profile").string(Paths.withoutDirectory(capture));
		if (revisions.length > 0)
			manifest.name("liveRevisions").strings(revisions);
		if (status == 0)
			manifest.name("perfetto").string(Paths.withoutDirectory(trace));
		else
			Console.writeError('haxeon: Perfetto export failed (status $status): $errors\n');
		HostFiles.writeText(Paths.join([directory, "capture.json"]),
			manifest.endObject().endObject().toString() + "\n");
		return status == 0 ? trace : null;
	}

	static function allocatePort():Int {
		for (_ in 0...20) {
			var port = 20000 + SystemRandom.next(40000);
			switch TcpListener.bind(new SocketAddress(IpAddress.loopback(), port)) {
				case Ok(listener):
					_ = listener.close();
					return port;
				case Err(_):
			}
		}
		throw new InternalError("Could not find a free diagnostics port for profiling");
	}
}
