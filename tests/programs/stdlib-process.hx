import haxe.io.Eof;
import sys.io.Process;

// sys.io.Process runs a command as Haxe's does: directly with arguments, through the shell without, with its output and
// error as inputs, its input as an output, and its exit code.
function main():Int {
	var arguments = Sys.args(), echo = arguments.indexOf(ECHO);
	if (echo >= 0) {
		// The child half of the Windows test: each argument it received, length-prefixed, so none can blur into another.
		var out = new StringBuf();
		for (argument in arguments.slice(echo + 1))
			out.add(argument.length + ":" + argument + ";");
		Sys.stdout().writeString(out.toString());
		Sys.stdout().flush();
		return 0;
	}
	if (Sys.systemName() == "Windows")
		return windows();
	var direct = new Process("sh", ["-c", "printf 'one\\ntwo'; printf oops >&2; exit 3"]);
	if (direct.stdout.readAll().toString() != "one\ntwo" || direct.stderr.readAll().toString() != "oops")
		return 1;
	if (direct.exitCode() != 3 || direct.exitCode(false) != 3)
		return 2;
	if (direct.getPid() <= 0)
		return 3;
	direct.close();
	// Arguments are passed as they are, not split or expanded by a shell.
	var literal = new Process("printf", ["%s|", "a b", "$HOME"]);
	if (literal.stdout.readAll().toString() != "a b|$HOME|")
		return 4;
	literal.close();
	var shell = new Process("echo shell | tr a-z A-Z");
	if (shell.stdout.readLine() != "SHELL")
		return 5;
	try {
		shell.stdout.readLine();
		return 6;
	} catch (_:Eof) {}
	if (shell.exitCode() != 0)
		return 7;
	shell.close();
	var cat = new Process("cat");
	cat.stdin.writeString("ping\npong");
	cat.stdin.close();
	if (cat.stdout.readLine() != "ping" || cat.stdout.readAll().toString() != "pong" || cat.exitCode() != 0)
		return 8;
	cat.close();
	var sleeper = new Process("sleep", ["5"]);
	if (sleeper.exitCode(false) != null)
		return 9;
	sleeper.kill();
	if (sleeper.exitCode() == 0)
		return 10;
	sleeper.close();
	return 42;
}

final ECHO = "--stdlib-process-echo";

// On Windows sys.io.Process builds one command line, which CreateProcess runs without cmd.exe: arguments must reach the
// child exactly, cmd.exe's meta characters included, and only the shell form goes through cmd.exe.
function windows():Int {
	var sent = [
		"plain", "with space", 'say "hi"', "caret^", "a&b", "x|y", "<in>", "(paren)", "%PATH%", "!bang!", "semi;colon",
		"back\\slash", "C:\\dir\\", "C:\\with space\\", "trail\\\\", 'quote\\"', "", " ", "/flag", "a/b", "\\\\server\\share"
	];
	var program = Sys.executablePath(), loaded = Sys.programPath();
	// On HashLink the executable is the VM, which takes the .hl module first.
	var prefix = loaded != null && loaded != program ? [loaded, ECHO] : [ECHO];
	var child = new Process(program, prefix.concat(sent));
	var expected = new StringBuf();
	for (argument in sent)
		expected.add(argument.length + ":" + argument + ";");
	var received = child.stdout.readAll().toString();
	if (child.exitCode() != 0)
		return 21;
	child.close();
	if (received != expected.toString()) {
		Sys.stderr().writeString('expected ${expected.toString()}
received $received
');
		return 22;
	}
	// Without arguments the line goes to cmd.exe, so its operators work.
	var shell = new Process("echo one&echo two");
	if (shell.stdout.readLine() != "one" || shell.stdout.readLine() != "two" || shell.exitCode() != 0)
		return 23;
	shell.close();
	var status = new Process("exit 3");
	if (status.exitCode() != 3)
		return 24;
	status.close();
	// A quoted program in the shell line keeps its quotes.
	var quoted = new Process('"cmd" /C echo quoted');
	if (quoted.stdout.readLine() != "quoted" || quoted.exitCode() != 0)
		return 25;
	quoted.close();
	return 42;
}
