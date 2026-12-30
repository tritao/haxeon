import platform.HostSystem;
import runtime.NumberText;
import std.bytes.Bytes;
import std.fs.Files;
import std.io.BufferedReader;
import std.process.Child;
import std.process.Command;
import std.process.Environment;
import std.process.ExitStatus;
import std.process.OperatingSystem;
import std.process.ProcessError;
import std.time.Clock;

// This build's own directory: the test driver runs a program's builds at once, and on Windows in one directory.
final dir = "out/std-process-" + programStem();

// std.process starts programs and reads what they write: each stream piped, inherited or discarded, the environment and
// working directory set per command, waits with a timeout, a failure to start or wait a ProcessError and one of a child's
// streams an IoError. The children are this program
// again, started in a mode its first argument names, so the test is the same on every system.

function failure<T>(result:Result<T, ProcessError>):String
	return switch result {
		case Ok(_): "ok";
		case Err(error): error.describe();
	}

function streamFailure<T>(result:Result<T, std.io.IoError>):String
	return switch result {
		case Ok(_): "ok";
		case Err(error): error.describe();
	}

/** This program, started again in `mode`. */
function self(mode:String):Command {
	var program = Environment.programPath().toString(), executable = Environment.executablePath().toString();
	var command = program.endsWith(".hl") ? new Command(executable).arg(program) : new Command(program);
	return command.arg(mode);
}

/** What a child does, by its mode. */
function child(mode:String, rest:Array<String>):Int {
	switch mode {
		case "print":
			print(rest.join(" "));
			std.io.Stdio.stderr().writeText("to stderr").unwrap();
			return 0;
		case "leave-session":
			Environment.leaveSession();
			print("left");
			return 0;
		case "exit":
			return NumberText.parseIntPrefix(rest[0]) ?? 99;
		case "echo-input":
			var input = std.io.Stdio.stdin().readAll().unwrap();
			print("[" + input.toString() + "]");
			return 0;
		case "order":
			// print and std.io.Stdio write one stream, in the order written; a character split across
			// writes arrives whole.
			var output = std.io.Stdio.stdout(), e = Bytes.ofString("é");
			print("a");
			output.writeText("b").unwrap();
			output.writeText("c").unwrap();
			output.write(e, 0, 1).unwrap();
			output.write(e, 1, 1).unwrap();
			print("d");
			std.io.Stdio.stderr().writeText("e").unwrap();
			std.io.Stdio.stderr().writeText("f").unwrap();
			output.flush().unwrap();
			return 0;
		case "lines":
			// Lines read through the input's buffer, one longer than it, and a last line without its newline.
			var input = new BufferedReader(std.io.Stdio.stdin()), lengths = [];
			while (true) {
				var line = input.readLine().unwrap();
				if (line == null)
					break;
				lengths.push(line.byteLength());
			}
			print(lengths.join(","));
			return 0;
		case "reader":
			print("[" + std.io.Stdio.stdin().readText().unwrap() + "]");
			return 0;
		case "env":
			var value = Environment.variable(rest[0]);
			print(value == null ? "<unset>" : value);
			return 0;
		case "cwd":
			print(Files.workingDirectory().toString());
			return 0;
		case "flood":
			// More than a pipe holds, on both streams: a reader that drained one stream before the other would deadlock.
			var block = Bytes.alloc(1 << 20);
			block.fill(0, block.length, "o".code);
			std.io.Stdio.stdout().write(block).unwrap();
			std.io.Stdio.stdout().flush().unwrap();
			block.fill(0, block.length, "e".code);
			std.io.Stdio.stderr().write(block).unwrap();
			return 0;
		case "sleep":
			Clock.sleep(30);
			return 0;
		case _:
			return 99;
	}
}

function running():Int {
	var printed = self("print").arg("hello").arg("two words").output().unwrap();
	if (!printed.succeeded() || printed.stdoutText() != "hello two words" || printed.stderrText() != "to stderr")
		return 1;
	switch self("exit").arg("3").status() {
		case Ok(Exited(3)):
		case _: return 2;
	}
	var silent = self("print").arg("quiet").stdout(Discard).output().unwrap();
	if (silent.stdout.length != 0 || silent.stderrText() != "to stderr")
		return 3;
	var flood = self("flood").output(60).unwrap();
	if (flood.stdout.length != 1 << 20 || flood.stderr.length != 1 << 20 || flood.stdout.get(5) != "o".code)
		return 4;
	return 0;
}

function input():Int {
	var child = self("echo-input").stdin(Pipe).stdout(Pipe).spawn().unwrap();
	var stdin = child.stdin, stdout = child.stdout;
	if (stdin == null || stdout == null || child.stderr != null)
		return 10;
	// No newline: the child prints through the C runtime, whose text-mode stdout writes one as "\r\n" on Windows.
	stdin.writeText("line one;").unwrap();
	stdin.write(Bytes.ofString("xx-two-xx"), 3, 3).unwrap();
	stdin.close();
	if (stdout.readText().unwrap() != "[line one;two]" || !child.wait().unwrap().succeeded())
		return 11;
	child.close();
	var lines = self("lines").stdin(Pipe).stdout(Pipe).spawn().unwrap(), linesIn = lines.stdin, linesOut = lines.stdout;
	if (linesIn == null || linesOut == null)
		return 13;
	linesIn.writeText("short\r\n" + "".padEnd(20000, "x") + "\n\nend").unwrap();
	linesIn.close();
	if (linesOut.readText().unwrap() != "5,20000,0,3" || !lines.wait().unwrap().succeeded())
		return 14;
	lines.close();
	var order = self("order").output().unwrap();
	if (order.stdoutText() != "abcéd" || order.stderrText() != "ef")
		return 15;
	var reader = self("reader").stdin(Pipe).stdout(Pipe).spawn().unwrap(),
		readerIn = reader.stdin,
		readerOut = reader.stdout;
	if (readerIn == null || readerOut == null)
		return 16;
	readerIn.writeText("whole").unwrap();
	readerIn.close();
	if (readerOut.readText().unwrap() != "[whole]" || !reader.wait().unwrap().succeeded())
		return 17;
	reader.close();
	// Output()'s input is empty unless set otherwise.
	if (self("echo-input").output().unwrap().stdoutText() != "[]")
		return 12;
	return 0;
}

function environment():Int {
	var name = "STD_PROCESS_TEST_VALUE";
	Environment.setVariable(name, "inherited");
	if (Environment.variable(name) != "inherited" || Environment.variables().get(name) != "inherited")
		return 20;
	if (self("env").arg(name).output().unwrap().stdoutText() != "inherited")
		return 21;
	if (self("env").arg(name).env(name, "set").output().unwrap().stdoutText() != "set")
		return 22;
	if (self("env").arg(name).removeEnv(name).output().unwrap().stdoutText() != "<unset>")
		return 23;
	if (self("env").arg(name).clearEnv().env(name, "alone").output().unwrap().stdoutText() != "alone")
		return 24;
	Environment.removeVariable(name);
	if (Environment.variable(name) != null || self("env").arg(name).output().unwrap().stdoutText() != "<unset>")
		return 25;
	// The operating system, finer than Haxe's system name, and the temporary directory it names.
	var system = Environment.operatingSystem();
	var coarse = switch system {
		case Windows: "Windows";
		case MacOs, Ios: "Mac";
		case Linux, Android: "Linux";
		case Bsd: "BSD";
		case Unknown: "Unknown";
	};
	if (coarse != HostSystem.systemName())
		return 26;
	var temporary = Environment.temporaryDirectory();
	if (!temporary.isAbsolute() || !Files.metadata(temporary).unwrap().isDirectory())
		return 27;
	var variable = system == Windows ? "TMP" : "TMPDIR", held = Environment.variable(variable);
	Environment.setVariable(variable, "/elsewhere/tmp");
	var named = Environment.temporaryDirectory().toString();
	if (held == null)
		Environment.removeVariable(variable)
			else Environment.setVariable(variable, held);
	if (named != "/elsewhere/tmp")
		return 28;
	return configuration(system);
}

/** The configuration and cache directories, from the variables the system names them by. */
function configuration(system:OperatingSystem):Int {
	// Each case: the directory asked for, the variables to set, the directory expected (null for none), and the status when it
	// differs.
	var configurationDirectory = () -> Environment.configurationDirectory(),
		cacheDirectory = () -> Environment.cacheDirectory();
	var cases:Array<{
		directory:() -> Null<std.fs.Path>,
		variables:Map<String, String>,
		expected:Null<String>,
		failure:Int
	}> = switch system {
		case Windows: [
			{
				directory: configurationDirectory,
				variables: ["APPDATA" => "/elsewhere/appdata"],
				expected: "/elsewhere/appdata",
				failure: 29
			},
			{directory: configurationDirectory, variables: ["APPDATA" => ""], expected: null, failure: 33},
			{
				directory: cacheDirectory,
				variables: ["LOCALAPPDATA" => "/elsewhere/local"],
				expected: "/elsewhere/local",
				failure: 35
			},
			{directory: cacheDirectory, variables: ["LOCALAPPDATA" => ""], expected: null, failure: 36}
		];
		case MacOs, Ios: [
			{
				directory: configurationDirectory,
				variables: ["HOME" => "/elsewhere/home"],
				expected: "/elsewhere/home/Library/Application Support",
				failure: 29
			},
			{
				directory: cacheDirectory,
				variables: ["HOME" => "/elsewhere/home"],
				expected: "/elsewhere/home/Library/Caches",
				failure: 35
			},
			{directory: configurationDirectory, variables: ["HOME" => ""], expected: null, failure: 33},
			{directory: cacheDirectory, variables: ["HOME" => ""], expected: null, failure: 36}
		];
		case _: [
			{
				directory: configurationDirectory,
				variables: ["XDG_CONFIG_HOME" => "/elsewhere/config"],
				expected: "/elsewhere/config",
				failure: 29
			},
			// A relative XDG_CONFIG_HOME or XDG_CACHE_HOME is ignored, as the XDG specification says.
			{
				directory: configurationDirectory,
				variables: ["XDG_CONFIG_HOME" => "relative/config", "HOME" => "/elsewhere/home"],
				expected: "/elsewhere/home/.config",
				failure: 33
			},
			{
				directory: configurationDirectory,
				variables: ["XDG_CONFIG_HOME" => "", "HOME" => ""],
				expected: null,
				failure: 34
			},
			{
				directory: cacheDirectory,
				variables: ["XDG_CACHE_HOME" => "/elsewhere/cache"],
				expected: "/elsewhere/cache",
				failure: 35
			},
			{
				directory: cacheDirectory,
				variables: ["XDG_CACHE_HOME" => "relative/cache", "HOME" => "/elsewhere/home"],
				expected: "/elsewhere/home/.cache",
				failure: 36
			},
			{directory: cacheDirectory, variables: ["XDG_CACHE_HOME" => "", "HOME" => ""], expected: null, failure: 37}
		];
	};
	var names = ["APPDATA", "LOCALAPPDATA", "HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME"],
		held = [for (name in names) Environment.variable(name)];
	var status = 0;
	for (check in cases) {
		for (name => value in check.variables)
			Environment.setVariable(name, value);
		var found = check.directory();
		if ((found == null ? null : found.toString()) != check.expected) {
			status = check.failure;
			break;
		}
	}
	for (index in 0...names.length) {
		var value = held[index];
		if (value == null)
			Environment.removeVariable(names[index]);
		else
			Environment.setVariable(names[index], value);
	}
	return status;
}

function directories():Int {
	Files.removeTree(dir).unwrap();
	Files.createDirectory(dir + "/inside").unwrap();
	var inside = Files.canonical(dir + "/inside").unwrap().toString();
	var reported = self("cwd").directory(inside).output().unwrap().stdoutText();
	if (Files.canonical(reported).unwrap().toString() != inside)
		return 30;
	var before = Files.workingDirectory().toString();
	if (!Files.setWorkingDirectory(dir + "/missing").match(Err(NotFound))
		|| Files.workingDirectory().toString() != before)
		return 31;
	Files.setWorkingDirectory(dir + "/inside").unwrap();
	var moved = Files.canonical(Files.workingDirectory()).unwrap().toString();
	Files.setWorkingDirectory(before).unwrap();
	if (moved != inside)
		return 32;
	Files.removeTree(dir).unwrap();
	return 0;
}

function failures():Int {
	if (failure(new Command("std-process-no-such-program").spawn()) != "program not found")
		return 40;
	if (failure(self("print").directory("out/std-process-missing").spawn()) != "working directory not found")
		return 41;
	var threw = false;
	try
		new Command("")
	catch (error:Exception)
		threw = true;
	return threw ? 0 : 42;
}

function stopping():Int {
	var sleeper = self("sleep").stdin(Pipe).spawn().unwrap();
	if (sleeper.pid <= 0 || sleeper.exitStatus() != null)
		return 50;
	if (failure(sleeper.wait(0.2)) != "timed out")
		return 51;
	sleeper.terminate();
	var ended = sleeper.wait(30).unwrap();
	var windows = Environment.operatingSystem() == OperatingSystem.Windows;
	if (windows ? ended.succeeded() : !ended.match(Signaled(15)))
		return 52;
	if (!windows && ended.describe() != "signal 15 (SIGTERM)")
		return 58;
	sleeper.close();
	sleeper.close();
	var threw = false;
	try
		sleeper.kill()
	catch (error:Exception)
		threw = true;
	if (!threw || !sleeper.isClosed())
		return 54;
	var killed = self("sleep").spawn().unwrap();
	killed.kill();
	if (!(windows ? !killed.wait(30).unwrap().succeeded() : killed.wait(30).unwrap().match(Signaled(9))))
		return 55;
	killed.close();
	// A scoped child still running at the end of its scope is ended and reaped.
	{
		scoped var dropped = self("sleep").spawn().unwrap();
		if (dropped.exitStatus() != null)
			return 56;
	}
	// Writing to a child that has exited: on Windows a write is queued for the pipe, so the failure comes with a later one.
	var gone = self("exit").arg("0").stdin(Pipe).spawn().unwrap(), stdin = gone.stdin;
	if (stdin == null)
		return 53;
	while (gone.exitStatus() == null)
		Clock.sleep(0.01);
	var refused = "ok", chunk = Bytes.alloc(65536);
	for (_ in 0...100) {
		refused = streamFailure(stdin.write(chunk));
		if (refused != "ok")
			break;
		Clock.sleep(0.01);
	}
	gone.close();
	if (refused != "closed")
		return 53;
	switch self("sleep").output(0.2) {
		case Err(TimedOut):
		case _: return 57;
	}
	return 0;
}

/** Whether a process runs, by its id, and a child that leaves its starter's session still runs and ends normally. */
function liveness():Int {
	if (!Environment.isRunning(Environment.id()))
		return 100;
	if (Environment.isRunning(0) || Environment.isRunning(-1))
		return 101;
	var child = self("exit").arg("0").spawn().unwrap(), id = child.pid;
	child.wait().unwrap();
	child.close();
	// Waited for, so reaped: no zombie keeps the id. The systems hand ids out in turn, so it is not reused this soon.
	if (Environment.isRunning(id))
		return 102;
	var left = self("leave-session").output().unwrap();
	if (!left.succeeded() || left.stdoutText() != "left")
		return 103;
	return 0;
}

function programStem():String {
	#if wasm
	return "";
	#else
	return Environment.programPath().name().split(".")[0];
	#end
}

function main():Int {
	var arguments = Environment.arguments();
	if (arguments.length > 0)
		return child(arguments[0], arguments.slice(1));
	var failed = 0;
	for (step in [running, input, environment, directories, failures, stopping, liveness])
		if (failed == 0)
			failed = step();
	return failed == 0 ? 42 : failed;
}
