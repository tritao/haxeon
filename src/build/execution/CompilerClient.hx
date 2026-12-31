package build.execution;

import build.execution.ExecutionAction.ActionFlags;
import compiler.core.DynamicJson;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.TextDigest;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.CompilerServerRequest;
import compiler.driver.CompilerServerProtocol.CompilerServerResponse;
import compiler.driver.CompilerServerProtocol.EditorAnalysis;
import compiler.driver.CompilerServerProtocol.EditorAnswer;
import compiler.driver.CompilerServerProtocol.EditorQuery;
import compiler.driver.CompilerServerProtocol.ServedDiagnostic;
import compiler.driver.CompilerServerResponses;
import compiler.driver.ResponseFile;
import platform.BuildOutput;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.UserCache;
import project.ManifestSchema.ManifestObject;
import project.Sdk;
import runtime.NumberText;
import runtime.SystemRandom;
import std.bytes.Bytes;
import std.fs.FileTree;
import std.fs.Files;
import std.net.TcpStream;
import std.process.Command;
import std.process.Environment;
import std.process.ShellQuote;
import std.regex.Regex;
import std.text.Format;
import std.time.Clock;

private typedef Connection = {
	final socket:TcpStream;
	final token:String;
}

/** Where a project's check session is (`CompilerClient.checkSessionLink`): its server's rendezvous, and the check's arguments. */
typedef CheckSessionLink = {
	final state:String;
	final arguments:Array<String>;
}

/**
 * A typed lint a compile server runs (`CompilerClient.lint`): that of a project's check, in the session the check keeps, in place
 * of the check, for which `haxeon lint` builds the project as `haxeon check` does with one of these (`LoweringContext.lint`); or
 * one of its own, which lints across the projects of a workspace.
 */
class ServedLint {
	/** What the server is asked, given the check's arguments. */
	public final request:(arguments:Array<String>) -> CompilerServerRequest;

	/**
	 * Whether a compile server linted the files: false when none could be reached or started, or when a file is not a source of
	 * the program it checks (`CompilerServerProtocol.LINT_OUTSIDE_PROGRAM`), and the command lints in a process of its own.
	 */
	public var served(default, null) = false;

	/** Where the lines go that a lint prints, those for standard error with `error`; null to print them as they come. */
	final output:Null<(text:String, error:Bool) -> Void>;

	public function new(escaping request:(arguments:Array<String>) -> CompilerServerRequest,
			?output:(text:String, error:Bool) -> Void) {
		this.request = request;
		this.output = output;
	}

	/** Prints `text`, a finding or, with `error`, a line for standard error. */
	public function print(text:String, error:Bool):Void {
		var output = output;
		if (output != null)
			output(text, error);
		else if (error)
			BuildOutput.error(text);
		else
			BuildOutput.line(text);
	}

	/** The status a server answered with, which is the lint's unless it did not serve the files. */
	public function answered(status:Int):Int {
		served = status != CompilerServerProtocol.LINT_OUTSIDE_PROGRAM;
		return served ? status : 0;
	}
}

/**
 * Whether a compile may start (`CompilerClient.tryAdmit`): with what ends its reservation, or by how many bytes memory is short beside the compiles
 * under way (0 when it only waits for idle workers to end).
 */
private enum Admission {
	Admitted(done:() -> Void);
	Short(missing:Float);
}

/**
 * Starts/reuses a private project worker. Unsupported hosts retain the one-shot compiler. Workers of every
 * build root share one per-user session directory, so the resident limits bound the whole machine.
 */
class CompilerClient {
	static inline final BINARY_SAMPLE_BYTES = 65536;

	/**
	 * How long publishing a worker program retries its rename: on Windows Defender holds a file just written, and a build fell
	 * back to one-shot compilation for a rename that would have worked a moment later.
	 */
	static inline final PUBLISH_RETRY_SECONDS = 10.0;

	/** How long a build waits for a worker it started to listen. */
	static inline final WORKER_READY_SECONDS = 30.0;

	/**
	 * The compiler build that names a worker program. A watch memoizes its choice to keep the same compiler across edits.
	 * Replacing a prebuilt program or changing the sources it was built from selects a new worker. `profilePort` is the
	 * profiled worker's diagnostics port as written in its identity, or null.
	 */
	public static function workerVersion(command:String, compilerSource:Null<String>, home:String, buildRoot:String,
			profilePort:Null<String>,
			?session:build.BuildSession, ?program:build.AotCompiler.CompilerProgram, ?sourceDigest:String):String {
		// A request states its passes and checks (`CompileOptions`), so one worker serves every combination of them.
		var roots = compilerRoots(compilerSource),
			programFiles = program == null ? [build.HashLinkPath.executable(home)] : program.command,
			hasDigest = program != null || sourceDigest != null,
			inputs = (hasDigest ? [] : roots).concat(program == null ? programFiles : []),
			contentInputs = program == null ? [] : [for (path in programFiles) 'program:${binaryIdentity(path)}'],
			dependencies:Array<Null<String>> = program != null ? [program.sourceDigest]
				: (sourceDigest != null ? [sourceDigest] : []);
		// A checkout's stamp check or caller's `sourceDigest` already walked the stdlib. A release's stamp is checked against its manifest.
		if (!hasDigest || compilerSource == null)
			inputs.push(Sdk.stdlib(home));
		// What builds the worker's bytecode from the sources (`build.CompilerSources.builder`) is part of its identity.
		if (program == null && compilerSource != null)
			inputs.push(build.CompilerSources.builder(compilerSource));
		var identity = ExecutionAction.create(new ActionId("compiler-session-v11"
			+ (profilePort == null ? "" : ":profile:" + profilePort)
			+ (program != null && program.native ? ":aot" : "")), [], inputs, [], "",
			ExecutionAction.ActionKind.Process(command, roots, home, new Map()),
			new ActionFlags().content(contentInputs));
		if (session == null)
			return ActionFingerprint.compute(identity, buildRoot, HostSystem.systemName(), dependencies);
		var memoKey = DynamicJson.stringify([
			identity.id.key(),
			command,
			compilerSource,
			home,
			buildRoot,
			HostSystem.systemName(),
			programFiles
		]);
		return session.workerVersion(memoKey, () -> {
			var version = ActionFingerprint.compute(identity, buildRoot, HostSystem.systemName(), dependencies,
				session.digests);
			var detail = 'compiler worker version $version (kept for this watch session)';
			println(BuildOutput.color ? '\x1b[2;36mhaxeon:\x1b[0m \x1b[2m$detail\x1b[0m'
				: 'haxeon: $detail');
			return version;
		});
	}

	/**
	 * Identifies a prebuilt compiler binary (`haxeon-aot`) for the local worker session key without hashing tens of megabytes on
	 * an empty digest store: small binaries are hashed in full, while large ones combine their stat signature with the SHA-256
	 * of their first and last 64 KiB (headers, build-id, and trailer).
	 */
	static function binaryIdentity(path:String):String {
		if (!HostFiles.exists(path))
			return "missing:" + path;
		if (HostFiles.isDirectory(path))
			return "directory:" + path;
		var stat = HostFiles.status(path);
		if (stat.size <= BINARY_SAMPLE_BYTES * 2)
			return "full:" + path + ":" + std.crypto.Sha256.digest(HostFiles.readBytes(path)).toHex();
		scoped var input = HostFiles.open(path, Read);
		var sample = Bytes.alloc(BINARY_SAMPLE_BYTES * 2);
		HostFiles.readExactly(input, sample, 0, BINARY_SAMPLE_BYTES);
		input.seek(-BINARY_SAMPLE_BYTES, End).unwrap();
		HostFiles.readExactly(input, sample, BINARY_SAMPLE_BYTES, BINARY_SAMPLE_BYTES);
		return "sampled:" + path + ":" + stat.dev + ":" + stat.ino + ":" + stat.size + ":" + stat.modifiedMilliseconds
			+ ":"
			+ stat.changedMilliseconds + ":" + std.crypto.Sha256.digest(sample).toHex();
	}

	/**
	 * What `HAXEON_COMPILER_SERVER` asks for: `0` for no server, `once` for one that ends with the build, anything else for one that
	 * stays for the next edit. Not set, a build in a continuous integration job (`CI`) has none: no edit follows it, and a server
	 * takes more than twice the memory for what it keeps. A watch, whose session is `watched`, has edits there too.
	 */
	static function serverMode(watched:Bool):Null<String> {
		var asked = ProcessRunner.environmentValue("HAXEON_COMPILER_SERVER");
		if (asked != null || watched)
			return asked;
		var integration = ProcessRunner.environmentValue("CI");
		return integration == null || integration == "" || integration == "0" || integration == "false" ? null : "0";
	}

	/**
	 * Compiles `arguments` in the project's worker. `command` is the program the compile action names (the VM in a checkout);
	 * `sources` is the compiler the build runs, of which the worker is built by `build.CompilerSources.builder`. Its source is
	 * null for a release: it has only the compiler it ships (`build.AotCompiler.program`). With a `profilePort` the worker
	 * runs bytecode on the VM, which serves a profiler on that diagnostics port (`haxeon build --compiler-profile-port`).
	 */
	public static function run(command:String, sources:build.AotCompiler.SourcesDigest, arguments:Array<String>,
			buildRoot:String, projectRoot:String, output:String, target:String, fallback:() -> Int,
			?session:build.BuildSession, background:Bool = false, ?profilePort:Int, ?lint:ServedLint):Int {
		var home = sources.home, compilerSource = sources.compilerSource;
		var serverMode = serverMode(session != null || profilePort != null);
		// A one-shot server keeps no session for a lint to share.
		var digest = TextDigest.sha256(DynamicJson.stringify([projectRoot, buildRoot, output, target])),
			outputKey = digest.slice(digest.startIndex(), digest.utf8Bytes().textIndex(16));
		if (serverMode == "once")
			return background ? 0 : lint != null ? fallback() : runOneShotServer(command, sources, arguments, buildRoot,
				fallback, session, false, profilePort, outputKey);
		// On Windows the interpreted CLI (scripts/haxeon.cmd) starts a worker but never connects to it, so only the
		// compiled CLI uses one there.
		if (serverMode == "0"
			|| (!HostSystem.isLinux() && !HostSystem.isMac()
			&& !HostSystem.isWindows()))
			return fallback();
		var retried = false;
		// Ends the compile's reservation (`admit`), made once for both tries.
		var releaseMemory:Null<() -> Void> = null;
		while (true) {
			var connection:Null<Connection> = null;
			var release:Null<() -> Void> = null, releaseStart:Null<() -> Void> = null;
			var statePath:Null<String> = null, received = false;
			try {
				var directory = preparedSessionDirectory();
				// The compiler built ahead of time serves when it is current, else a release's compiler bytecode
				// (`build.AotCompiler.program`). A profiled worker runs bytecode built here, with the VM's diagnostics port.
				var prebuilt = profilePort == null ? build.AotCompiler.programOf(sources) : null;
				// Changes to the compiler, runtime sources, or launch environment select a new worker.
				// Only bytecode is shared between projects. A worker's patch baseline belongs to one output.
				var version = workerVersion(command, compilerSource, home, buildRoot, portText(profilePort), session,
					prebuilt, prebuilt == null && compilerSource != null ? sources.value() : null),
					key = version + "-" + outputKey;
				statePath = Paths.join([directory, key + ".json"]);
				var workerArtifact = Paths.join([directory, version + ".hl"]),
					// Whether the native build's worker can be copied, checked before the lock: it walks the compiler's sources.
					// Only a first build in this session directory needs it.
					prebuiltWorker = prebuilt == null && compilerSource != null && !HostFiles.exists(workerArtifact)
						? build.CompilerSources.prebuiltWorker(home, compilerSource,
						session == null ? null : session.digests) : null;
				// The live worker a watch already compiles with refuses to retire (CompilerServer), so reaching it needs only its
				// own start lock (disabled on retry so a worker that exited goes through normal startup), and an edit never waits
				// for memory the worker mostly has.
				var warm = !retried && session != null && session.liveCompiled
					&& session.workerPings.exists(statePath);
				if (releaseMemory == null) {
					releaseMemory = admit(directory, outputKey, statePath, warm, !background);
					// A compile ahead of the edits is not worth waiting for.
					if (releaseMemory == null)
						return 0;
				}
				// Serialize starts of this worker across a fixed pool of 64 lock files (`start-00.lock`..`start-3f.lock`);
				// builds of other workers do not wait for this worker to compile or boot.
				releaseStart = lockStart(directory, key);
				var reached = warm ? connect(statePath) : null;
				if (reached == null) {
					release = lockSessions(directory);
					reached = connect(statePath);
				}
				connection = reached;
				if (connection == null) {
					var logPath = Paths.join([directory, key + ".log"]),
						// The worker program, to which the state path is the last argument.
						program:Array<String>;
					if (prebuilt != null)
						program = prebuilt.command.concat(["serve"]);
					else {
						// Release the machine-wide session lock before building the worker's bytecode, which can take tens of
						// seconds; a pooled build lock (`build-00.lock`..`build-3f.lock`) serializes concurrent builds of this
						// version without stalling unrelated builds.
						if (release != null) {
							release();
							release = null;
						}
						program = buildWorkerProgram(directory, version, compilerSource, home, profilePort, session,
							prebuiltWorker);
					}
					if (release != null) {
						release();
						release = null;
					}
					startWorkerProcess(home, program, statePath, logPath);
					connection = awaitWorker(statePath);
					if (connection == null)
						throw new InternalError("Compiler worker did not become ready; see " + logPath);
				}
				releaseStart();
				releaseStart = null;
				if (session != null && !session.workerPings.exists(statePath))
					session.workerPings.set(statePath, Clock.unixTime());
				var socket = connection.socket,
					sent = background ? arguments : withQueryStore(arguments, buildRoot, home);
				setTimeouts(socket, 600);
				CompilerServerProtocol.writeRequest(socket, connection.token,
					background ? Background(sent) : lint != null ? lint.request(sent) : Compile(sent));
				if (release != null)
					release();
				release = null;
				var responses = new CompilerServerResponses(socket);
				while (true) {
					var response = responses.next();
					received = true;
					switch response {
						case Message(text):
							if (lint != null)
								lint.print(text, false);
							else
								BuildOutput.line(text);
						case Diagnostics(text):
							if (lint != null)
								lint.print(text, true);
							else
								BuildOutput.error(text);
						case FileDiagnostics(_, _) | QueryAnswer(_):
							throw new InternalError("A compile server answered a build as it answers an editor");
						case Status(code):
							_ = socket.close();
							connection = null;
							if (release != null)
								release();
							release = null;
							if (code == 0)
								recordPeak(directory, outputKey, statePath);
							if (releaseMemory != null)
								releaseMemory();
							releaseMemory = null;
							if (!background && statePath != null && sent.indexOf("--no-output") >= 0)
								linkCheckSession(buildRoot, statePath, sent);
							// Retiring other workers takes the machine-wide session lock and up to a second per busy worker: with a
							// dozen resident it held a live edit's rebuild 20-26 s after its patch was applied, and the watch took
							// no other save meanwhile. A watch's build returns at once and leaves it for when the watch is idle
							// (a later build's replaces it), which keeps the pass short (`retireWhenIdle`); a build
							// without a session retires before it returns.
							var retiredVersion = version, retiredKey = key;
							if (session != null) {
								var activeSession:build.BuildSession = session;
								activeSession.whenIdle("retire-compiler-workers",
									() -> retireWhenIdle(activeSession, directory, retiredVersion, retiredKey));
							} else
								retireOthers(directory, version, key);
							return lint != null ? lint.answered(code) : code;
					}
				}
			} catch (error:Exception) {
				if (release != null)
					release();
				if (releaseStart != null)
					releaseStart();
				if (connection != null)
					try
						_ = connection.socket.close()
					catch (_:Exception) {}
				// A connection queued at idle shutdown closes after the worker drops its rendezvous and saves history.
				if (!retried && !received && connection != null && statePath != null) {
					var state = readState(statePath);
					if (state == null || state.token != connection.token) {
						retried = true;
						continue;
					}
				}
				if (releaseMemory != null)
					releaseMemory();
				if (lint != null)
					lint.print("Compiler session unavailable; linting in a process of its own: " + '$error',
						false);
				else
					BuildOutput.line("Compiler session unavailable; using one-shot compilation: " + '$error');
				return fallback();
			}
		}
	}

	/**
	 * Compiles once through a one-shot compile server (`CompilerServer --once`, ADR 0025 Slice D2.2): the server answers
	 * the client as soon as the output is published, closes the connection, flushes its query store off the client's wait
	 * path, removes its rendezvous file, and exits without leaving a resident worker behind. Falls back to `fallback` on
	 * unsupported hosts or if the one-shot server cannot start. `profilePort` is as for `run`.
	 */
	public static function runOneShotServer(command:String, sources:build.AotCompiler.SourcesDigest,
			arguments:Array<String>, buildRoot:String, fallback:() -> Int, ?session:build.BuildSession,
			waitForFlush:Bool = false, ?profilePort:Int, ?outputKey:String):Int {
		if ((!HostSystem.isLinux() && !HostSystem.isMac()
			&& !HostSystem.isWindows()))
			return fallback();
		var home = sources.home, compilerSource = sources.compilerSource;
		var connection:Null<Connection> = null;
		var statePath:Null<String> = null;
		var releaseMemory:Null<() -> Void> = null;
		try {
			var directory = preparedSessionDirectory();
			if (outputKey != null)
				releaseMemory = admit(directory, outputKey);
			var prebuilt = profilePort == null ? build.AotCompiler.programOf(sources) : null;
			var program:Array<String>;
			if (prebuilt != null)
				program = prebuilt.command.concat(["serve", "--once"]);
			else {
				var version = workerVersion(command, compilerSource, home, buildRoot, portText(profilePort), session,
					null,
					compilerSource != null ? sources.value() : null);
				var workerArtifact = Paths.join([directory, version + ".hl"]);
				var prebuiltWorker = compilerSource != null && !HostFiles.exists(workerArtifact)
					? build.CompilerSources.prebuiltWorker(home, compilerSource,
					session == null ? null : session.digests) : null;
				program = buildWorkerProgram(directory, version, compilerSource, home, profilePort, session,
					prebuiltWorker)
					.concat(["--once"]);
			}
			var nonce = Format.hex(SystemRandom.next(0x3fffffff), 8) + "-"
				+ Format.hex(SystemRandom.next(0x3fffffff), 8);
			var name = "once-" + (outputKey == null ? "" : outputKey + "-") + nonce;
			statePath = Paths.join([directory, name + ".json"]);
			var logPath = Paths.join([directory, name + ".log"]);
			startWorkerProcess(home, program, statePath, logPath);
			connection = awaitWorker(statePath);
			if (connection == null)
				throw new InternalError("One-shot compiler server did not become ready; see " + logPath);
			var socket = connection.socket;
			setTimeouts(socket, 600);
			CompilerServerProtocol.writeRequest(socket, connection.token,
				Compile(withQueryStore(arguments, buildRoot, home)));
			var responses = new CompilerServerResponses(socket);
			while (true) {
				switch responses.next() {
					case Message(text):
						BuildOutput.line(text);
					case Diagnostics(text):
						BuildOutput.error(text);
					case FileDiagnostics(_, _) | QueryAnswer(_):
						throw new InternalError("A compile server answered a build as it answers an editor");
					case Status(code):
						_ = socket.close();
						connection = null;
						if (outputKey != null && code == 0)
							recordPeak(directory, outputKey, statePath);
						if (releaseMemory != null)
							releaseMemory();
						releaseMemory = null;
						if (waitForFlush && statePath != null) {
							var flushDeadline = Clock.unixTime() + 30;
							while (HostFiles.exists(statePath) && Clock.unixTime() < flushDeadline)
								Clock.sleep(0.05);
						}
						return code;
				}
			}
		} catch (error:Exception) {
			if (connection != null)
				try
					_ = connection.socket.close()
				catch (_:Exception) {}
			if (releaseMemory != null)
				releaseMemory();
			BuildOutput.line("One-shot compiler server unavailable; using direct compilation: "
				+ '$error');
			return fallback();
		}
	}

	static function buildWorkerProgram(directory:String, version:String, compilerSource:Null<String>, home:String,
			profilePort:Null<Int>, ?session:build.BuildSession, ?prebuiltWorker:String):Array<String> {
		var workerArtifact = Paths.join([directory, version + ".hl"]);
		var releaseBuild = lockBuild(directory, version + "-worker");
		try {
			ensureArtifact(compilerSource, workerArtifact, home, build.CompilerSources.WORKER_MAIN,
				session == null ? null : session.digests, true, prebuiltWorker);
		} catch (error:Exception) {
			releaseBuild();
			throw error;
		}
		releaseBuild();
		var program = build.HashLinkPath.compilerVm(home);
		if (profilePort != null) {
			program.push("--diagnostics");
			program.push('$profilePort');
		}
		program.push(workerArtifact);
		return program;
	}

	static inline function portText(port:Null<Int>):Null<String>
		return port == null ? null : '$port';

	/**
	 * Connects to a worker just started, or null when it did not become ready. The executable built ahead of time listens
	 * within a few tens of milliseconds, which the build waits on, so the first second is polled often; a worker on the VM
	 * that takes longer is polled seldom.
	 */
	static function awaitWorker(statePath:String):Null<Connection> {
		var started = Clock.unixTime(),
			connection:Null<Connection> = null;
		while (connection == null && Clock.unixTime() < started + WORKER_READY_SECONDS) {
			Clock.sleep(Clock.unixTime() < started + 1 ? 0.002 : 0.05);
			connection = connect(statePath);
		}
		return connection;
	}

	static function startWorkerProcess(home:String, program:Array<String>, statePath:String, logPath:String):Void {
		if (HostSystem.isWindows()) {
			if (startWindowsWorker(home, program.concat([statePath]), logPath) != 0)
				throw new InternalError("Could not start compiler worker");
		} else {
			var libraryVariable = HostSystem.isMac() ? "DYLD_LIBRARY_PATH" : "LD_LIBRARY_PATH",
				existingLibraryPath = ProcessRunner.environmentValue(libraryVariable),
				libraryEntries = build.HashLinkPath.libraryPath(home),
				libraryPath = (existingLibraryPath != null && !existingLibraryPath.isEmpty()
					? libraryEntries.concat([existingLibraryPath]) : libraryEntries)
					.filter(value -> !value.isEmpty())
					.join(":"),
				launch = program.concat([statePath]).map(ShellQuote.posix).join(" ");
			// The shell redirects its own three streams first, so neither the worker nor the subshell that
			// `&` makes of the command list can keep the caller's pipes open after the build exits. The worker
			// leaves the build's session itself (CompilerServer.serve).
			var status = new Command("sh").args([
				"-c",
				"exec < /dev/null > " + ShellQuote.posix(logPath) + " 2>&1; umask 077; cd "
					+ ShellQuote.posix(home)
					+ " && export "
					+ libraryVariable
					+ "="
					+ ShellQuote.posix(libraryPath) // The shell ignores SIGHUP for the worker instead of nohup: macOS strips DYLD_* from what a system
					// binary such as nohup starts, and the worker would start without the runtime's library path.
					+ " && trap '' HUP && "
					+ launch
					+ " &"
			]).status();
			if (!status.match(Ok(Exited(0))))
				throw new InternalError("Could not start compiler worker");
		}
	}

	/**
	 * Pings each worker a session uses once a third of its idle timeout has passed, so a watch session keeps its warm worker
	 * for as long as it runs. A ping is a request that does nothing, sent without waiting for an answer: a worker busy
	 * compiling reads it from its accept queue later, and an inherited copy of a socket cannot keep a worker alive the way an
	 * open connection would, so once the session ends or dies its workers exit within their idle timeout. A worker that is
	 * gone is forgotten; the next build starts a new one and registers it again.
	 */
	public static function keepWorkersAlive(session:build.BuildSession):Void {
		var now = Clock.unixTime();
		for (statePath in [for (path in session.workerPings.keys()) path]) {
			var due = session.workerPings.get(statePath);
			if (due != null && due > now)
				continue;
			var interval = pingWorker(statePath);
			if (interval == null)
				session.workerPings.remove(statePath);
			else
				session.workerPings.set(statePath, now + interval);
		}
	}

	/** Pings one worker; the seconds until the next ping is due, or null when no worker that understands pings answers. */
	static function pingWorker(statePath:String):Null<Float> {
		var state = readState(statePath);
		// A worker from before pings would take one for a compile request.
		if (state == null || state.idleSeconds <= 0)
			return null;
		var idleSeconds = state.idleSeconds;
		var connection = connect(statePath);
		if (connection == null)
			return null;
		try {
			CompilerServerProtocol.writeRequest(connection.socket, connection.token, Ping);
			_ = connection.socket.close();
		} catch (_:Exception) {
			try
				_ = connection.socket.close()
			catch (_:Exception) {}
			return null;
		}
		return Math.max(0.25, idleSeconds / 3);
	}

	/** The state a worker published, or null when there is none a client can reach. */
	static function readState(statePath:String):Null<CompilerServerState> {
		var text:Null<String> = try HostFiles.readText(statePath) catch (_:Exception) null;
		return text == null ? null : CompilerServerProtocol.decodeState(text);
	}

	static function connect(statePath:String, retirement:Bool = false):Null<Connection> {
		var state = readState(statePath);
		if (state == null || (retirement && !state.canRetire))
			return null;
		var socket:Null<TcpStream> = null;
		try {
			var opened = switch TcpStream.connectTo("127.0.0.1", state.port, 0.2) {
				case Ok(stream): stream;
				case Err(_): return null;
			}
			socket = opened;
			setTimeouts(opened, 0.2);
			return {socket: opened, token: state.token};
		} catch (_:Exception) {
			if (socket != null)
				_ = socket.close();
			return null;
		}
	}

	/** Makes reads and writes on `socket` fail after waiting `seconds`. */
	static function setTimeouts(socket:TcpStream, seconds:Float):Void {
		socket.setReadTimeout(seconds).unwrap();
		socket.setWriteTimeout(seconds).unwrap();
	}

	static function hexDigit(code:Int):Int
		return code >= "0".code && code <= "9".code ? code - "0".code : code - "a".code + 10;

	static function pooledLockName(prefix:String, key:String):String {
		var digest = TextDigest.sha256(key).utf8Bytes(),
			slot = ((hexDigit(digest.get(0)) << 4) | hexDigit(digest.get(1))) & 0x3f;
		return prefix + "-" + Format.hex(slot, 2) + ".lock";
	}

	/** Maps a worker key onto a fixed pool of 64 start locks (`start-00.lock`..`start-3f.lock`) across all platforms. */
	static function startLockName(key:String):String
		return pooledLockName("start", key);

	/** Maps a build version or digest onto a fixed pool of 64 build locks (`build-00.lock`..`build-3f.lock`) across all platforms. */
	static function buildLockName(key:String):String
		return pooledLockName("build", key);

	/** One OS lock serializes session cleanup and worker reuse across processes. */
	static function lockSessions(directory:String, waitSeconds:Float = 120):() -> Void
		return lockFile(directory, "sessions.lock", waitSeconds);

	/** Serializes starting a worker for `key` using the fixed 64-slot start lock pool. */
	static function lockStart(directory:String, key:String, waitSeconds:Float = 120):() -> Void
		return lockFile(directory, startLockName(key), waitSeconds);

	/** Serializes compiling a worker or one-shot artifact for `key` using the fixed 64-slot build lock pool. */
	static function lockBuild(directory:String, key:String, waitSeconds:Float = 120):() -> Void
		return lockFile(directory, buildLockName(key), waitSeconds);

	/** Acquires an OS file lock at `directory`/`fileName`. */
	static function lockFile(directory:String, fileName:String, waitSeconds:Float = 120):() -> Void
		return ProcessLock.acquire(Paths.join([directory, fileName]), "compiler session startup or cleanup",
			waitSeconds);

	/**
	 * Refreshes the modification time of a reused bytecode artifact so `removeStaleFiles` (24 h cutoff) will not drop it
	 * while in use. Returns false when the file vanished concurrently and must be built again.
	 */
	static function refreshArtifactTime(artifact:String):Bool {
		try {
			if (!HostSystem.isWindows()) {
				if (!HostFiles.exists(artifact))
					return false;
				_ = new Command("touch").args(["-c", artifact]).status();
				return HostFiles.exists(artifact);
			}
			var stat = HostFiles.status(artifact),
				refreshCutoff = (Clock.unixTime() - 12 * 60 * 60) * 1000;
			if (stat.modifiedMilliseconds >= refreshCutoff)
				return true;
			// Replace atomically via a fresh copy so the new file gets a current mtime without modifying bytes in place.
			var temporary = artifact + ".tmp." + '${SystemRandom.next(0x3fffffff)}';
			try {
				HostFiles.copy(artifact, temporary);
				AtomicFile.replaceFile(temporary, artifact, PUBLISH_RETRY_SECONDS);
			} catch (_:Exception) {
				_ = FileTree.removeAll(temporary);
			}
			return HostFiles.exists(artifact);
		} catch (_:Exception) {
			return HostFiles.exists(artifact);
		}
	}

	/**
	 * Publish complete bytecode while holding a lock that serializes builds of `artifact`. The worker the native build compiled
	 * beside the VM is copied when it is current (`build.CompilerSources.prebuiltWorker`), so a first build does not compile it
	 * again. A caller that checked that already passes `prebuiltChecked` and what it found.
	 */
	static function ensureArtifact(compilerSource:Null<String>, artifact:String, home:String, mainClass:String,
			?digests:ContentDigestCache, prebuiltChecked:Bool = false, ?prebuiltWorker:String):Void {
		if (HostFiles.exists(artifact) && refreshArtifactTime(artifact))
			return;
		var sources = buildableSources(compilerSource, home),
			// A directory: the self-hosted compiler writes files beside its output, of which only the bytecode is kept.
			identity = build.CompilerSources.identity(home, sources),
			temporary = artifact + ".tmp." + '${SystemRandom.next(0x3fffffff)}',
			built = Paths.join([temporary, "program.hl"]);
		try {
			Files.createDirectory(temporary).unwrap();
			var selfHosted = build.CompilerSources.selfHostedCompiler(sources),
				status:Int,
				prebuilt = mainClass != build.CompilerSources.WORKER_MAIN ? null : prebuiltChecked
					? prebuiltWorker : build.CompilerSources.prebuiltWorker(home,
					sources, digests);
			if (prebuilt != null) {
				HostFiles.copy(prebuilt, built);
				status = 0;
			} else if (selfHosted != null) {
				// As the CLI is built: the checkout's compiler on the VM.
				var compilerArtifact:String = selfHosted;
				var vm = build.HashLinkPath.compilerVm(home);
				status = ProcessRunner.run(vm[0],
					vm.slice(1).concat([compilerArtifact]).concat(build.CompilerSources.selfHostedArguments(sources,
					mainClass, built,
					Paths.join([temporary, "sources.txt"]))),
					build.CompilerSources.checkout(sources), runtimeLibraryEnvironment(home));
			} else
				throw new InternalError('Cannot build $mainClass: the checkout has no self-hosted compiler '
					+ '(${build.CompilerSources.builder(sources)})');
			if (status != 0 || !HostFiles.exists(built))
				throw new InternalError("Could not compile " + mainClass);
			// Sources edited meanwhile may or may not be in the program, which then goes by its own bytes.
			if (build.CompilerSources.identity(home, sources) == identity)
				HostFiles.writeText(artifact + TextDigest.PROGRAM_IDENTITY_SUFFIX, identity);
			AtomicFile.replaceFile(built, artifact, PUBLISH_RETRY_SECONDS);
			_ = FileTree.removeAll(temporary);
		} catch (error:Exception) {
			_ = FileTree.removeAll(temporary);
			throw error;
		}
	}

	/** What is left when neither the compile server nor the one-shot compiler could run: says so, and fails. */
	static function noCompiler():Int {
		BuildOutput.error("No compiler could run: no compiler worker and no one-shot compiler");
		return 1;
	}

	/**
	 * Compiles as every `haxeon` command does: in the project's resident compile server, else in a one-shot HashLink build of the
	 * compiler. The arguments are the compiler's own (`CompilerArguments`); `profilePort` is as for `run`.
	 */
	public static function compile(command:String, sources:build.AotCompiler.SourcesDigest, arguments:Array<String>,
			buildRoot:String, projectRoot:String, output:String, target:String, ?session:build.BuildSession,
			?profilePort:Int):Int
		return run(command, sources, arguments, buildRoot, projectRoot, output, target,
			() -> runOneShot(command, sources, withUnitCache(arguments, buildRoot), buildRoot,
			runtimeLibraryEnvironment(sources.home),
			noCompiler), session, false, profilePort);

	/**
	 * Runs the requests `path` lists in one compiler process that then ends, never a compile server
	 * (`CompilerBatch.SHARED`), and returns its status.
	 */
	public static function sharedBatch(command:String, sources:build.AotCompiler.SourcesDigest, path:String,
			buildRoot:String):Int {
		var arguments = [compiler.driver.CompilerBatch.SHARED, path];
		return runOneShot(command, sources, arguments, buildRoot, runtimeLibraryEnvironment(sources.home),
			noCompiler);
	}

	/**
	 * Lints as `lint` asks, across the projects of the workspace in `directory` (`CompilerServerProtocol.LintWorkspace`), in a
	 * compile server the workspace's lints have to themselves, which keeps what they typed until it idles out. The status is
	 * as `lint`'s.
	 */
	public static function lintWorkspace(home:String, directory:String, lint:ServedLint):Int {
		var compilerSource = Environment.variable("HAXEON_COMPILER_SOURCE"),
			sources = new build.AotCompiler.SourcesDigest(home, compilerSource == null || compilerSource == ""
				? build.AotCompiler.sources(home) : compilerSource, null),
			prebuilt = Sdk.source(home) == null ? build.AotCompiler.programOf(sources) : null;
		return run(prebuilt != null ? prebuilt.command[0] : build.HashLinkPath.executable(home), sources, [],
			directory, directory, "lint", "lint", () -> 0, null, false, null, lint);
	}

	/**
	 * Lints as `lint` asks in the session the project's compile server keeps for the check `arguments` describes
	 * (`CompilerServerProtocol.Lint`), starting the server as a check does when none runs. The findings are printed as they
	 * come, and the status is the lint's; when no server serves it (`ServedLint.served`), nothing is printed but why, and the
	 * caller lints in a process of its own.
	 */
	public static function lint(command:String, sources:build.AotCompiler.SourcesDigest, arguments:Array<String>,
			buildRoot:String, projectRoot:String, output:String, target:String, lint:ServedLint):Int
		return run(command, sources, arguments, buildRoot, projectRoot, output, target, () -> 0, null, false, null,
			lint);

	/**
	 * The file through which the session a project's check keeps is found (`checkSessionLink`): under the build root, beside the
	 * project's query store.
	 */
	public static function checkSessionPath(buildRoot:String):String
		return Paths.join([buildRoot, ".haxeon", "check-session.json"]);

	/**
	 * Records that the compile server publishing its state at `statePath` keeps the session of the check `arguments` describe,
	 * so a language server can analyse in it (`analyzeInCheckSession`). Written after each request a check or lint sends, so it is
	 * never older than the manifest of the check it describes (`editor.lsp.CheckSessions`); a failed write leaves the editor
	 * analysing on its own.
	 */
	static function linkCheckSession(buildRoot:String, statePath:String, arguments:Array<String>):Void {
		var path = checkSessionPath(buildRoot),
			text = DynamicJson.stringify({state: statePath, arguments: arguments});
		try {
			AtomicFile.writeText(path, text);
		} catch (_:Exception) {}
	}

	/**
	 * The session a project's last check kept, as `linkCheckSession` recorded it at `path`: the rendezvous of its compile server
	 * and the check's arguments. Null when there is none or the file does not describe one.
	 */
	public static function checkSessionLink(path:String):Null<CheckSessionLink> {
		var state:Null<String> = null, items:Null<Array<Dynamic>> = null;
		try {
			var link = ManifestObject.parseJson(HostFiles.readText(path), path);
			state = link.nullableString("state");
			items = link.optionalArray("arguments");
		} catch (_:Exception) {
			return null;
		}
		if (state == null || items == null)
			return null;
		var arguments:Array<String> = [];
		for (item in items) {
			if (!(item is String))
				return null;
			arguments.push(cast item);
		}
		return {state: state, arguments: arguments};
	}

	/**
	 * Analyses as an editor asks in the session `link` names (`CompilerServerProtocol.Analyze`): the diagnostics of each file of
	 * the program, by the path the analysis named it with. Only a server that already runs is reached: an editor never starts one.
	 * Null when none answers, which leaves the editor analysing on its own, or once `token` is cancelled while the server has not
	 * answered yet (it may be busy with a build): the connection is closed, and the server drops the answer.
	 */
	public static function analyzeInCheckSession(link:CheckSessionLink, analysis:EditorAnalysis,
			?token:compiler.core.CancellationToken):Null<Map<String, Array<ServedDiagnostic>>> {
		var served:Map<String, Array<ServedDiagnostic>> = [];
		return askCheckSession(link, Analyze(link.arguments, analysis), token, 4.0, response -> switch response {
			case FileDiagnostics(file, diagnostics):
				served.set(file, diagnostics);
			case _:
		}) ? served : null;
	}

	/**
	 * Answers an editor's query (`CompilerServerProtocol.EditorQueryKind`) in the session `link` names
	 * (`CompilerServerProtocol.Query`), as `analyzeInCheckSession` analyses in it. Null when none answers or `token` is cancelled
	 * first; an answer whose `loaded` is false says the session's program has not loaded the file.
	 */
	public static function queryInCheckSession(link:CheckSessionLink, query:EditorQuery,
			?token:compiler.core.CancellationToken):Null<EditorAnswer> {
		var answer:Null<EditorAnswer> = null;
		return askCheckSession(link, Query(link.arguments, query), token, 1.5, response -> switch response {
			case QueryAnswer(given):
				answer = given;
			case _:
		}) ? answer : null;
	}

	/**
	 * Sends an editor's `request` to the server of the session `link` names and gives `take` each response before the status;
	 * whether it answered status 0. Only a server that already runs is reached: an editor never starts one. False when none
	 * answers within `waitTimeoutSeconds` (e.g. a busy build server), which leaves the editor answering on its own, or once
	 * `token` is cancelled while the server has not answered yet: the connection is closed, and the server drops the request
	 * (`CompilerServer`).
	 */
	static function askCheckSession(link:CheckSessionLink, request:CompilerServerRequest,
			token:Null<compiler.core.CancellationToken>, waitTimeoutSeconds:Float,
			take:(CompilerServerResponse) -> Void):Bool {
		var connection = connect(link.state);
		if (connection == null)
			return false;
		var socket = connection.socket;
		try {
			var deadline = Clock.unixTime() + waitTimeoutSeconds;
			setTimeouts(socket, waitTimeoutSeconds + 5.0);
			CompilerServerProtocol.writeRequest(socket, connection.token, request);
			// The whole answer is written at once when the request is served: until then it can be given up.
			while (true) {
				if (token != null && token.cancelled) {
					_ = socket.close();
					return false;
				}
				if (Clock.unixTime() >= deadline) {
					_ = socket.close();
					return false;
				}
				if (socket.waitReadable(0.05).unwrap())
					break;
			}
			var responses = new CompilerServerResponses(socket);
			while (true)
				switch responses.next() {
					case Status(code):
						_ = socket.close();
						return code == 0;
					case response:
						take(response);
				}
		} catch (_:Exception) {
			try
				_ = socket.close()
			catch (_:Exception) {}
			return false;
		}
	}

	/**
	 * `arguments`, a build the worker serves, with the build cache (query store) it keeps in the shared user cache
	 * (`UserCache.directory("queries")`, ADR 0025, D1), so a worker that starts again builds on the work of the one before
	 * while total disk usage stays bounded globally across projects: unless the request names a cache mode
	 * (`--build-cache=off` among them) or is live, whose sessions keep their history otherwise.
	 * A build without a worker keeps none (`withUnitCache`).
	 *
	 * Build cache precedence: explicit `--build-cache=` flag > `HAXEON_BUILD_CACHE` env var
	 * > `HAXEON_QUERY_STORE` env var > `UserCache.directory("queries")`.
	 */
	public static function withQueryStore(arguments:Array<String>, buildRoot:String, ?home:String):Array<String> {
		var result = withUnitCache(arguments, buildRoot);
		if (arguments.indexOf("--live") >= 0 || names(arguments, "--build-cache="))
			return result;
		var store = firstNonEmptyEnv("HAXEON_BUILD_CACHE", "HAXEON_QUERY_STORE");
		return result.concat([
			"--build-cache=" + (store != null && store != "on" ? store : UserCache.directory("queries"))
		]);
	}

	/**
	 * `arguments` with the compilation unit cache every build reads and writes, in a worker or not: a program's compile without it
	 * would leave the units its libraries' own compiles saved unread, `--unit-input` ones among them. None for a live build.
	 *
	 * Unit cache precedence: explicit `--unit-cache=` flag > `HAXEON_UNIT_CACHE` env var
	 * > `UserCache.directory("unit-cache")` (`--unit-cache=off` or `HAXEON_UNIT_CACHE=off` disables it).
	 */
	public static function withUnitCache(arguments:Array<String>, buildRoot:String):Array<String>
		return arguments.indexOf("--live") >= 0 || names(arguments, "--unit-cache=") ? arguments
			: arguments.concat(["--unit-cache=" + resolvedUnitCache(null, buildRoot)]);

	/** Whether one of `arguments` is the option `prefix` with a value. */
	static function names(arguments:Array<String>, prefix:String):Bool {
		for (argument in arguments)
			if (argument.startsWith(prefix))
				return true;
		return false;
	}

	/**
	 * Resolves the effective `--unit-cache=` value (`explicit` > `HAXEON_UNIT_CACHE` env var
	 * > `UserCache.directory("unit-cache")`). Returns `"off"` when unit caching is disabled.
	 * Read-only fallback layers are configured separately via `HAXEON_UNIT_CACHE_READONLY`.
	 */
	public static function resolvedUnitCache(explicit:Null<String>, buildRoot:String):String {
		if (explicit != null && explicit.trim() != "" && explicit.trim() != "on")
			return explicit.trim();
		var envUnit = firstNonEmptyEnv("HAXEON_UNIT_CACHE", "");
		if (envUnit != null && envUnit != "on")
			return envUnit;
		return UserCache.directory("unit-cache");
	}

	static function firstNonEmptyEnv(primary:String, fallback:String):Null<String> {
		var value = primary == "" ? null : ProcessRunner.environmentValue(primary);
		if (value != null && value.trim() != "")
			return value.trim();
		value = fallback == "" ? null : ProcessRunner.environmentValue(fallback);
		if (value != null && value.trim() != "")
			return value.trim();
		return null;
	}

	/** The roots of the compiler's sources, none for a release. */
	static function compilerRoots(compilerSource:Null<String>):Array<String>
		return compilerSource == null ? [] : build.CompilerSources.roots(compilerSource);

	/** The compiler's sources, to build it from; a release has none, so only the compiler it ships runs there. */
	static function buildableSources(compilerSource:Null<String>, home:String):String {
		if (compilerSource == null)
			throw new InternalError('This Haxeon release has no current compiler to run (${build.AotCompiler.bytecode(home)}); '
				+ "install the release again");
		return compilerSource;
	}

	/** The environment a compiler run by HashLink needs to find its native libraries. */
	public static function runtimeLibraryEnvironment(home:String):Map<String, String> {
		var variable = switch HostSystem.systemName() {
			case "Windows": "PATH";
			case "Mac": "DYLD_LIBRARY_PATH";
			case _: "LD_LIBRARY_PATH";
		};
		var directories = build.HashLinkPath.libraryPath(home),
			existing = ProcessRunner.environmentValue(variable);
		if (existing != null && !existing.isEmpty())
			directories.push(existing);
		var environment = new Map<String, String>();
		environment.set(variable, directories.join(HostSystem.isWindows() ? ";" : ":"));
		return environment;
	}

	/**
	 * Compiles once without a resident worker by running the compiler as a HashLink program, which is several times faster
	 * than interpreting it. `fallback` (the interpreter) remains for hosts without that path.
	 */
	public static function runOneShot(command:String, sources:build.AotCompiler.SourcesDigest, arguments:Array<String>,
			buildRoot:String, environment:Map<String, String>, fallback:() -> Int):Int {
		var home = sources.home, compilerSource = sources.compilerSource;
		// The compiler built ahead of time, or a release's bytecode, when it is current, on every platform.
		final prebuilt = build.AotCompiler.programOf(sources);
		if (prebuilt != null)
			return ResponseFile.launch(arguments,
				passed -> ProcessRunner.run(prebuilt.command[0], prebuilt.command.slice(1).concat(passed), home,
				environment));
		// Elsewhere only a one-shot compiler built by the self-hosted compiler runs on the VM; else the interpreter does.
		if (!HostSystem.isLinux() && !HostSystem.isMac()
			&& (compilerSource == null || build.CompilerSources.selfHostedCompiler(compilerSource) == null))
			return fallback();
		var hashlink = build.HashLinkPath.executable(home),
			artifact:String;
		try {
			if (!HostFiles.exists(hashlink))
				throw new InternalError("missing " + hashlink);
			var directory = preparedSessionDirectory(),
				identity = new ExecutionAction(new ActionId("compiler-one-shot-v2"), [],
					compilerRoots(compilerSource).concat([Sdk.stdlib(home)])
					.concat(compilerSource == null ? [] : [build.CompilerSources.builder(compilerSource)]), [], "",
					ExecutionAction.ActionKind.Process(command, compilerRoots(compilerSource), home, new Map()));
			artifact = Paths.join([
				directory,
				ActionFingerprint.compute(identity, buildRoot, HostSystem.systemName(), []) + ".hl"
			]);
			// Built under a pooled build lock (`build-00.lock`..`build-3f.lock`), not the one every worker start takes: a first
			// build compiles the compiler here for many seconds, and other builds starting their workers meanwhile must not wait
			// for it.
			var releaseBuild = lockBuild(directory,
				Paths.withoutExtension(Paths.withoutDirectory(artifact)) + "-one-shot");
			try {
				ensureArtifact(compilerSource, artifact, home, "compiler.driver.CompilerMain");
			} catch (error:Exception) {
				releaseBuild();
				throw error;
			}
			releaseBuild();
			var release = lockSessions(directory);
			try {
				removeStaleFiles(directory, Paths.withoutDirectory(artifact));
			} catch (error:Exception) {
				release();
				throw error;
			}
			release();
		} catch (error:Exception) {
			BuildOutput.line("Compiled one-shot compiler unavailable; interpreting the compiler: "
				+ '$error');
			return fallback();
		}
		var vm = build.HashLinkPath.compilerVm(home);
		return ResponseFile.launch(arguments,
			passed -> ProcessRunner.run(vm[0], vm.slice(1).concat([artifact]).concat(passed), home, environment));
	}

	/**
		Windows has no setsid or nohup: a small script run by `cmd` redirects the worker's three streams to its log and
		`start /b` returns at once.

		The script is not run through `Sys.command`. That starts `cmd` inheriting every inheritable handle of this
		process, including the pipes a caller reads this build's output from, and `cmd` hands them on to the worker
		even with its standard streams redirected. The caller then saw end of output only when the worker exited on its
		idle timeout, 90 s after the build. `std.process.Command` lets the child inherit only its three streams (here
		none), so the worker holds nothing of the caller's. A detached child leaves this process's job where the job
		allows breakaway and stays inside it otherwise (a sandbox); either way it outlives this process.

		The paths reach the script through the environment: the spawn quotes each argument for C programs, which `cmd`
		does not parse, and a batch file is read in the OEM code page, which cannot spell every path.
	 **/
	static function startWindowsWorker(home:String, launchArguments:Array<String>, logPath:String):Int {
		var existingPath = ProcessRunner.environmentValue("PATH"),
			pathEntries = build.HashLinkPath.libraryPath(home),
			path = (existingPath != null && !existingPath.isEmpty() ? pathEntries.concat([existingPath]) : pathEntries)
				.filter(value -> !value.isEmpty())
				.join(";");
		var keys = ["PATH", "HAXEON_WORKER_LOG"],
			values = [path, logPath],
			launch:Array<String> = [];
		for (index in 0...launchArguments.length) {
			keys.push("HAXEON_WORKER_" + index);
			values.push(launchArguments[index]);
			launch.push('"%HAXEON_WORKER_$index%"');
		}
		// Each invocation writes its own batch file and removes it once `cmd` finishes spawning the worker, avoiding
		// concurrent overwrites of a shared launcher script.
		var nonce = Format.hex(SystemRandom.next(0x3fffffff), 8) + "-"
			+ Format.hex(SystemRandom.next(0x3fffffff), 8),
			script = Paths.join([Paths.directory(logPath), "start-worker-" + nonce + ".cmd"]),
			content = '@start "" /b ${launch.join(" ")} > "%HAXEON_WORKER_LOG%" 2>&1 < nul\r\n';
		HostFiles.writeText(script, content);
		var shell = ProcessRunner.environmentValue("ComSpec");
		if (shell == null || shell.isEmpty())
			shell = "cmd.exe";
		try {
			var command = new std.process.Command(shell).args(["/d", "/c", script]).directory(home)
				.stdin(Discard).stdout(Discard).stderr(Discard).detached();
			for (index in 0...keys.length)
				command.env(keys[index], values[index]);
			var starter = switch command.spawn() {
				case Ok(child): child;
				case Err(error): throw new InternalError("Could not start the compiler worker: " + error.describe());
			},
				poll = () -> switch starter.exitStatus() {
				case null: -1;
				case Exited(code): code;
				case Signaled(signal): 128 + signal;
			},
				close = () -> starter.close();
			// `start /b` returns as soon as the worker exists.
			var deadline = Clock.unixTime() + 30, status = poll();
			while (status == -1 && Clock.unixTime() < deadline) {
				Clock.sleep(0.01);
				status = poll();
			}
			close();
			_ = FileTree.removeAll(script);
			return status;
		} catch (error:Exception) {
			_ = FileTree.removeAll(script);
			throw error;
		}
	}

	/**
	 * The session directory, which only this user can reach: the lock and worker metadata in it are checked to be, so a
	 * directory inheriting other entries (%LOCALAPPDATA%'s SYSTEM and Administrators on Windows) is made private as
	 * `chmod 700` does.
	 */
	static function preparedSessionDirectory():String {
		var directory = sessionDirectory();
		Files.createDirectory(Paths.directory(directory)).unwrap();
		switch std.fs.Files.createPrivateDirectory(std.fs.Path.of(directory)) {
			case Ok(_):
			case Err(error):
				throw new InternalError('Could not make the compiler session directory $directory private: ${error.describe()}');
		}
		return HostFiles.fullPath(directory);
	}

	/** The per-user directory holding worker programs, connection metadata, and logs. */
	static function sessionDirectory():String {
		var configured = ProcessRunner.environmentValue("HAXEON_COMPILER_SESSION_DIR");
		if (configured != null && !configured.isEmpty())
			return configured;
		var local = HostSystem.isWindows() ? ProcessRunner.environmentValue("LOCALAPPDATA") : null;
		if (local != null && !local.isEmpty())
			return Paths.join([local, "haxeon", "compiler"]);
		var cache = ProcessRunner.environmentValue("XDG_CACHE_HOME");
		if (cache == null || cache.isEmpty()) {
			var homeDirectory = ProcessRunner.environmentValue(HostSystem.isWindows() ? "USERPROFILE" : "HOME");
			cache = Paths.join([homeDirectory == null ? "" : homeDirectory, ".cache"]);
		}
		return Paths.join([cache, "haxeon", "compiler"]);
	}

	/** The most memory all workers together may hold, when the user sets one below what the machine has free. */
	static function memoryLimit():Null<Float> {
		var megabytes = positiveSetting("HAXEON_COMPILER_MEMORY_MB", 0);
		return megabytes == 0 ? null : megabytes * 1024.0 * 1024.0;
	}

	/** The digest of the output a worker compiles, from its state file's name: empty when the name has none. */
	static function outputOf(statePath:String):String {
		var parts = Paths.withoutExtension(Paths.withoutDirectory(statePath)).split("-");
		return parts.length < 2 ? "" : parts[1];
	}

	/**
	 * Records what the compile of `outputKey` took, for the next one (`CompilerMemory.expected`). Only one that succeeded says
	 * that: one that stopped at an error took less.
	 */
	static function recordPeak(directory:String, outputKey:String, statePath:Null<String>):Void {
		var state = !CompilerMemory.measured || statePath == null ? null : readState(statePath),
			pid = state == null ? null : state.pid;
		if (pid != null)
			CompilerMemory.recordPeak(directory, outputKey, pid);
	}

	/**
	 * Waits until there is memory for the compile of `outputKey`, whose worker, if one runs, publishes `ownState`, and notes that
	 * it runs until the result is called. When memory is short, idle workers retire first, the least recently used one before
	 * the others; then the compile waits for others to end. It never waits when no other compile runs, nor longer than
	 * `MEMORY_WAIT_SECONDS`, so a wrong estimate delays a build and does not stop it. A `warm` compile starts at once. Null when
	 * memory is short and the caller does not wait (`waits`).
	 *
	 * The caller holds no lock: whoever it waits for may need it.
	 */
	static function admit(directory:String, outputKey:String, ?ownState:String, warm:Bool = false,
			waits:Bool = true):Null<() -> Void> {
		if (!CompilerMemory.measured)
			return () -> {};
		var expected = CompilerMemory.expected(directory, outputKey);
		if (warm)
			return CompilerMemory.reserve(directory, outputKey, expected);
		var deadline = Clock.unixTime() + MEMORY_WAIT_SECONDS,
			told = false,
			// The workers asked to retire, with the time by which their memory should be free.
			asked:Map<String, Float> = [];
		while (true) {
			var release = lockSessions(directory);
			try {
				var admitted = tryAdmit(directory, outputKey, ownState, expected, asked,
					Clock.unixTime() >= deadline);
				release();
				switch admitted {
					case Admitted(done):
						return done;
					case Short(missing):
						if (!waits)
							return null;
						if (missing > 0 && !told) {
							told = true;
							BuildOutput.line('Waiting for memory: other compiles are running, and this one needs about '
								+ '${Math.ceil(missing / 1048576)} MB more than is free');
						}
				}
			} catch (error:Exception) {
				release();
				throw error;
			}
			Clock.sleep(MEMORY_POLL_SECONDS);
		}
	}

	/** One look at the machine's memory for `admit`, under the session lock, so of two compiles one sees the other's reservation. */
	static function tryAdmit(directory:String, outputKey:String, ownState:Null<String>, expected:Float,
			asked:Map<String, Float>, overdue:Bool):Admission {
		var running = CompilerMemory.running(directory),
			now = Clock.unixTime(),
			idle:Array<{path:String, modified:Float, memory:Float}> = [],
			residentOf:Map<String, Float> = [],
			own = 0.0,
			resident = 0.0,
			leaving = false;
		for (entry in HostFiles.readDirectory(directory)) {
			if (!entry.endsWith(".json"))
				continue;
			var path = Paths.join([directory, entry]), memory = workerMemory(path);
			if (memory == null || memory == 0)
				continue;
			resident += memory;
			var output = outputOf(path), known = residentOf.get(output);
			if (path == ownState)
				own = memory;
			residentOf.set(output, (known == null ? 0 : known) + memory);
			var until = asked.get(path);
			if (until != null)
				leaving = leaving || now < until;
			else if (path != ownState && !running.exists(output) && stateFileName().isMatch(entry))
				try
					idle.push({path: path, modified: HostFiles.status(path).modifiedMilliseconds, memory: memory})
				catch (_:Exception) {}
		}
		// Another request for this output is being served: this one waits for its worker, which takes nothing more for it.
		var need = running.exists(outputKey) ? 0 : expected - own,
			loads = [for (output => peak in running) {
				var held = residentOf.get(output);
				{expected: peak, resident: held == null ? 0 : held};
			}],
				missing = CompilerMemory.missing(need, CompilerMemory.free(resident, memoryLimit()), loads);
		if (missing <= 0 || overdue)
			return Admitted(CompilerMemory.reserve(directory, outputKey, expected));
		idle.sort((left, right) -> left.modified < right.modified ? -1 : (left.modified > right.modified ? 1 : 0));
		var freed = 0.0;
		if (!leaving)
			for (worker in idle) {
				if (freed >= missing)
					break;
				var answer = requestRetirement(worker.path, MEMORY_ANSWER_SECONDS);
				asked.set(worker.path, answer == false ? 0 : now + MEMORY_LEAVE_SECONDS);
				if (answer != false) {
					freed += worker.memory;
					leaving = true;
				}
			}
		if (!leaving && loads.length == 0)
			return Admitted(CompilerMemory.reserve(directory, outputKey, expected));
		return Short(loads.length == 0 ? 0 : missing - freed);
	}

	/** The longest a compile waits for others to free memory (`admit`). */
	static inline final MEMORY_WAIT_SECONDS = 600.0;

	/** The time between two looks at the machine's memory (`admit`). */
	static inline final MEMORY_POLL_SECONDS = 0.1;

	/** How long `admit` waits for an idle worker's answer, holding the session lock. */
	static inline final MEMORY_ANSWER_SECONDS = 0.3;

	/** How long a worker asked to retire may take to write its query store and end. */
	static inline final MEMORY_LEAVE_SECONDS = 5.0;

	static function positiveSetting(name:String, fallback:Int):Int {
		var value = ProcessRunner.environmentValue(name),
			parsed = value == null ? null : NumberText.parseIntPrefix(value);
		return parsed == null || parsed < 1 ? fallback : parsed;
	}

	/**
	 * A watch's retirement pass, run when the watch is idle and at most once every `IDLE_RETIRE_INTERVAL` seconds. It runs on
	 * the watch's thread, which notices no save meanwhile (a pass on a thread of its own stalled the watch for its whole
	 * length, run t2-b3-c, so it is short instead): it waits at most `IDLE_LOCK_SECONDS` for the session lock, which the
	 * next build also waits for to reach its worker, `IDLE_ANSWER_SECONDS` for each worker's answer, so a busy worker is
	 * skipped, and stops after `IDLE_RETIRE_SECONDS`. If throttled early or unable to acquire the lock, the task re-queues
	 * itself for a later idle tick rather than being dropped.
	 */
	static function retireWhenIdle(session:build.BuildSession, directory:String, version:String, key:String):Void {
		var now = Clock.unixTime();
		if (now < session.lastIdleRetire + IDLE_RETIRE_INTERVAL) {
			session.whenIdle("retire-compiler-workers", () -> retireWhenIdle(session, directory, version, key));
			return;
		}
		if (retireOthers(directory, version, key, IDLE_LOCK_SECONDS, IDLE_RETIRE_SECONDS, IDLE_ANSWER_SECONDS))
			session.lastIdleRetire = Clock.unixTime();
		else
			session.whenIdle("retire-compiler-workers", () -> retireWhenIdle(session, directory, version, key));
	}

	static inline final IDLE_RETIRE_SECONDS = 0.3;
	static inline final IDLE_ANSWER_SECONDS = 0.1;

	/** The least time between a watch's retirement passes (`retireWhenIdle`). */
	static inline final IDLE_RETIRE_INTERVAL = 30.0;

	/**
	 * `retireWorkers` under the session lock, waiting up to `lockSeconds` for it; never fails the build. Returns whether the
	 * lock was acquired and the retirement pass ran.
	 */
	static function retireOthers(directory:String, version:String, key:String, lockSeconds:Float = 120,
			retireSeconds:Float = RETIRE_SECONDS, answerSeconds:Float = 1):Bool {
		var release:Null<() -> Void> = null, ran = false;
		try {
			release = lockSessions(directory, lockSeconds);
			retireWorkers(directory, version, key, retireSeconds, answerSeconds);
			ran = true;
		} catch (_:Exception) {}
		if (release != null)
			release();
		return ran;
	}

	/**
	 * Retires workers that can never be reused (another compiler version for this same project), then the
	 * least recently used workers until at most `HAXEON_COMPILER_WORKERS` stay resident and, where memory is
	 * measured, enough of the machine's is free (`CompilerMemory.idleExcess`). The current worker always
	 * stays and counts against both limits, and a worker that is compiling is not asked. Live workers retain their normal idle window so an unrelated build cannot
	 * interrupt an edit's patch baseline.
	 *
	 * A worker busy with an editor's request answers only once it is done, so each request waits up to a second; with many
	 * resident workers that held a build's result for half a minute. The pass stops asking after `RETIRE_SECONDS`, leaving
	 * the rest to the next build that starts a worker.
	 */
	static function retireWorkers(directory:String, version:String, currentKey:String,
			retireSeconds:Float = RETIRE_SECONDS,
			answerSeconds:Float = 1):Void {
		var deadline = Clock.unixTime() + retireSeconds;
		var outputSuffix = currentKey.removePrefix(version),
			resident:Array<{statePath:String, modified:Float, memory:Float, busy:Bool}> = [],
			currentMemory = 0.0;
		// One listing serves the whole pass: a user's session directory holds thousands of logs and peaks, and every build
		// that compiled waits for this.
		var entries = HostFiles.readDirectory(directory),
			stateName = stateFileName(),
			compiling = CompilerMemory.running(directory, entries);
		for (entry in entries) {
			if (!entry.endsWith(".json") || !stateName.isMatch(entry))
				continue;
			var statePath = Paths.join([directory, entry]),
				memory = workerMemory(statePath);
			if (memory == null && !workerListening(statePath)) {
				// A PID may be invisible in this client's process namespace even while its worker is serving.
				try
					HostFiles.deleteFile(statePath)
				catch (_:Exception) {}
				continue;
			}
			if (entry == currentKey + ".json") {
				currentMemory = memory == null ? 0 : memory;
				continue;
			}
			var busy = compiling.exists(outputOf(statePath));
			if (!busy && entry.endsWith(outputSuffix + ".json") && Clock.unixTime() < deadline
				&& requestRetirement(statePath, answerSeconds) == true)
				continue;
			try
				resident.push({
					statePath: statePath,
					modified: HostFiles.status(statePath).modifiedMilliseconds,
					memory: memory == null ? 0 : memory,
					busy: busy
				})
			catch (_:Exception) {}
		}
		resident.sort((left, right) -> left.modified < right.modified ? -1 : (left.modified > right.modified ? 1 : 0));
		var limit = positiveSetting("HAXEON_COMPILER_WORKERS", 4),
			count = resident.length + 1,
			total = currentMemory;
		for (worker in resident)
			total += worker.memory;
		var excess = CompilerMemory.idleExcess(total, memoryLimit());
		for (worker in resident) {
			if ((count <= limit && excess <= 0) || Clock.unixTime() >= deadline)
				break;
			if (!worker.busy && requestRetirement(worker.statePath, answerSeconds) == true) {
				count--;
				excess -= worker.memory;
			}
		}
		removeStaleFiles(directory);
	}

	/**
	 * Resident bytes of the worker a state file describes: 0 when it cannot be measured, null when the
	 * recorded process no longer exists (or its pid now belongs to another program).
	 */
	static function workerMemory(statePath:String):Null<Float> {
		if (!HostSystem.isLinux())
			return 0;
		var state = readState(statePath);
		if (state == null)
			return 0;
		var pid = state.pid;
		if (pid == null)
			return 0;
		try {
			var process = "/proc/" + pid;
			if (!HostFiles.exists(process))
				return null;
			var commandLine = CompilerMemory.readProcFile(process + "/cmdline");
			if (!commandLine.contains(Paths.withoutDirectory(statePath)))
				return null;
			return CompilerMemory.ofProcess(pid);
		} catch (_:Exception) {
			return 0;
		}
	}

	static function stateFileName():Regex
		return Regex.compile("^[0-9a-f]{64}-[0-9a-f]{16}\\.json$").unwrap();

	/** How often the session directory is searched for abandoned files; they are kept for a day. */
	static inline final SWEEP_INTERVAL_SECONDS = 60 * 60;

	/**
	 * Drops abandoned session files after a day, except `keep`, the name of a program about to run. It looks at every file,
	 * so it runs once in `SWEEP_INTERVAL_SECONDS`, by the time of the `swept` file it leaves. Called under the session lock.
	 */
	static function removeStaleFiles(directory:String, ?keep:String):Void {
		var swept = Paths.join([directory, "swept"]);
		if (HostFiles.exists(swept)) {
			var age = Clock.unixTime() - HostFiles.status(swept).modifiedMilliseconds / 1000;
			// A time in the future, of a clock set back, does not put the next search off.
			if (age >= 0 && age < SWEEP_INTERVAL_SECONDS)
				return;
		}
		HostFiles.writeText(swept, "");
		var entries = HostFiles.readDirectory(directory),
			stateName = stateFileName(),
			programName = Regex.compile("^[0-9a-f]{64}\\.hl$").unwrap(),
			identityName = Regex.compile("^[0-9a-f]{64}\\.hl\\.identity$").unwrap(),
			logName = Regex.compile("^[0-9a-f]{64}-[0-9a-f]{16}\\.log$").unwrap(),
			temporaryName =
				Regex.compile("^([0-9a-f]{64}(\\.hl\\.tmp\\.[0-9]+|-[0-9a-f]{16}\\.json\\.([0-9a-f]{64}\\.tmp|touch\\.[0-9]+))|start-worker-[0-9a-f-]+\\.cmd|once-[0-9a-f-]+\\.(json(\\.[0-9a-f]{64}\\.tmp)?|log)|[0-9a-f]{16}\\.peak)$")
				.unwrap(),
			liveVersions:Map<String, Bool> = [],
			cutoff = (Clock.unixTime() - 24 * 60 * 60) * 1000;
		for (entry in entries) {
			if (!stateName.isMatch(entry))
				continue;
			var path = Paths.join([directory, entry]);
			try {
				if (HostFiles.status(path).modifiedMilliseconds < cutoff && !workerListening(path)) {
					HostFiles.deleteFile(path);
					continue;
				}
				liveVersions.set(entry.split("-")[0], true);
			} catch (_:Exception) {}
		}
		for (entry in entries) {
			var path = Paths.join([directory, entry]);
			try {
				var stale = (programName.isMatch(entry) && entry != keep
					&& !liveVersions.exists(Paths.withoutExtension(entry)))
					|| (identityName.isMatch(entry) && !HostFiles.exists(Paths.withoutExtension(path)))
					|| (logName.isMatch(entry) && !HostFiles.exists(Paths.withExtension(path, "json")))
					|| temporaryName.isMatch(entry);
				if (stale && HostFiles.status(path).modifiedMilliseconds < cutoff)
					_ = FileTree.removeAll(path);
			} catch (_:Exception) {}
		}
	}

	static function workerListening(statePath:String):Bool {
		var connection = connect(statePath);
		if (connection == null)
			return false;
		_ = connection.socket.close();
		return true;
	}

	/** How long a watch's idle retirement pass waits for the session lock (`retireOthers`). */
	static inline final IDLE_LOCK_SECONDS = 0.2;

	/** How long one build spends asking other workers to retire (`retireWorkers`). */
	static inline final RETIRE_SECONDS = 2.0;

	/**
	 * Asks the worker to retire: true only when it confirmed retirement (`Status(0)`), false when it refused as live workers do
	 * (`Status(1)`) or cannot be asked. Null when it did not answer in time: it is writing its query store before it ends, or
	 * is busy and retires once it is done.
	 */
	static function requestRetirement(statePath:String, answerSeconds:Float = 1):Null<Bool> {
		var connection = connect(statePath, true);
		if (connection == null)
			return false;
		var retired:Null<Bool> = null;
		try {
			CompilerServerProtocol.writeRequest(connection.socket, connection.token, Retire);
			setTimeouts(connection.socket, answerSeconds);
			retired = switch new CompilerServerResponses(connection.socket).next() {
				case Status(0): true;
				case _: false;
			};
		} catch (_:Exception) {}
		_ = connection.socket.close();
		return retired;
	}
}
