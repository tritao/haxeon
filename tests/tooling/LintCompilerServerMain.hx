import compiler.core.Paths;
import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.LintedFile;
import compiler.driver.CompilerServerResponses;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;
import std.net.TcpStream;
import std.thread.Thread;
import std.time.Clock;

/**
 * A compile server lints a project's files with a read-only typed rule (`CompilerServerProtocol.Lint`) in the session its check of
 * the project keeps (`TypedLint.findInSession`), and reports what the one-shot lint (`TypedLint.find`, which `LintMain` runs)
 * reports: before any check, after one, again with nothing changed, after an edit, whatever the session's analysis typed again, and
 * in a server restarted from the query store the check wrote. A check after a lint, or after a lint that failed to type, finds the
 * session as a check leaves it.
 */
private typedef Answer = {
	final messages:Array<String>;
	final diagnostics:Array<String>;
	final status:Int;
}

class LintCompilerServerMain {
	static final RULES = [
		"unbound-local",
		"module-namespace",
		"throw-non-exception",
		"no-typedef-mutation",
		"discarded-result",
		"unclosed-disposable",
		"undisposed-field",
		"mutex-defer-release"
	];

	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-compiler-server-" + SystemRandom.next(0x7fffffff)]),
			app = Paths.join([base, "app"]);
		HostFiles.createDirectory(Paths.join([app, "src/app"]));
		write(app, "haxeon.toml", [
			'version = 1',
			'entry = "app.Main"',
			'sourceRoots = ["src"]',
			'compat = ["haxe"]',
			'[package]',
			'name = "app"'
		]);
		write(app, "src/app/Settings.hx", [
			'package app;',
			'',
			'var hits = 0;',
			'',
			'function record():Void',
			'	hits++;',
			''
		]);
		write(app, "src/app/Main.hx", [
			'package app;',
			'',
			'import app.Settings;',
			'import std.Exception;',
			'',
			'function main() {',
			'	Settings.record();',
			'	trace(Settings.hits + app.Locals.unassigned() + app.Text.size("a/b"));',
			'	#if hl',
			'	if (std.process.Environment.arguments().length > 3)',
			'		throw 42;',
			'	#end',
			'	throw new Exception("done");',
			'}',
			''
		]);
		write(app, "src/app/Locals.hx", [
			'package app;',
			'',
			'function unassigned():Int {',
			'	var never;',
			'	return 1;',
			'}',
			''
		]);
		write(app, "src/app/Text.hx", [
			'package app;',
			'',
			'function size(text:String):Int',
			'	return text.byteLength() + text.utf8Bytes().indexOf("/");',
			'',
			'abstract Name(String) {',
			'	public function size():Int',
			'		return this.utf8Bytes().get(0);',
			'}',
			'',
			'typedef Point = {x:Int}',
			'',
			'function bump(p:Point):Void',
			'	p.x = 1;',
			'',
			'enum SaveErr { Full; }',
			'',
			'function maybeSave():Null<std.Result<Int, SaveErr>>',
			'	return Ok(1);',
			'',
			'class Res implements std.Disposable {',
			'	var kept:Null<Res> = null;',
			'	public function new() {}',
			'	public function dispose():Void {}',
			'}',
			'',
			'function lintFacts():Void {',
			'	maybeSave();',
			'	var leaked = new Res();',
			'	trace(leaked != null);',
			'	var lock = new std.thread.Mutex();',
			'	lock.acquire();',
			'}',
			''
		]);
		writeOwners(app, "", "", "");
		write(app, "src/app/Handles.hx", [
			'package app;',
			'',
			'function handles(owner:Owners.Owner):Void {',
			'	final method = owner.method();',
			'	final property = owner.property;',
			'	trace(method != property);',
			'}',
			''
		]);
		var sources = [for (name in ["Main", "Settings", "Locals", "Text", "Owners", "Handles"]) Paths.join([
			app,
			'src/app/$name.hx'
		])],
			files = [for (source in sources) {absolute: source, display: source.removePrefix(app + "/")}],
			check = [
				"--target=hl",
				"--compat=haxe",
				"--entry=app.Main",
				"--no-output",
				"--root=" + Paths.join([app, "src"]),
				"--stdlib=" + HostFiles.absolutePath("stdlib")
			].concat(sources);

		var statePath = Paths.join([base, "server.json"]);
		start(statePath);

		// Each rule finds something here, so an empty answer from a warm session cannot pass for agreement.
		agree("a session no check prepared", statePath, check, files);
		expectAnswer("the check", request(statePath, Compile(check)), 0);
		agree("the session the check prepared", statePath, check, files);
		agree("the same session again", statePath, check, files);

		// An edited body is typed again; the facts of the bodies that were not are still read.
		write(app, "src/app/Locals.hx", [
			'package app;',
			'',
			'function unassigned():Int {',
			'	var never;',
			'	var items = [];',
			'	return 1;',
			'}',
			''
		]);
		agree("the session after an edit", statePath, check, files);
		expectAnswer("a check after the lint", request(statePath, Compile(check)), 0);
		agree("the session after a check that followed a lint", statePath, check, files);

		// An edit that moves the bodies below it: their findings are read at their new lines.
		write(app, "src/app/Text.hx", [
			'package app;',
			'',
			'// Sizes of text.',
			'',
			'function size(text:String):Int',
			'	return text.byteLength() + text.utf8Bytes().indexOf("/");',
			'',
			'abstract Name(String) {',
			'	public function size():Int',
			'		return this.utf8Bytes().get(0);',
			'}',
			'',
			'typedef Point = {x:Int}',
			'',
			'function bump(p:Point):Void',
			'	p.x = 1;',
			'',
			'enum SaveErr { Full; }',
			'',
			'function maybeSave():Null<std.Result<Int, SaveErr>>',
			'	return Ok(1);',
			'',
			'class Res implements std.Disposable {',
			'	var kept:Null<Res> = null;',
			'	public function new() {}',
			'	public function dispose():Void {}',
			'}',
			'',
			'function lintFacts():Void {',
			'	maybeSave();',
			'	var leaked = new Res();',
			'	trace(leaked != null);',
			'	var lock = new std.thread.Mutex();',
			'	lock.acquire();',
			'}',
			''
		]);
		agree("the session after an edit that moves bodies", statePath, check, files);
		turnedOff(statePath, check, files);

		// A lint whose program does not type fails and reports what typed; the check after it finds the error, and the session
		// after the fix is whole again.
		write(app, "src/app/Settings.hx", [
			'package app;',
			'',
			'var hits = 0;',
			'',
			'function record():Void {',
			'	var wrong:String = 1;',
			'	hits++;',
			'}',
			''
		]);
		var failed = lintThrough(statePath, check, "unbound-local", files);
		expectStatus("a lint whose program does not type", failed.status, 1);
		expect(failed.errors.length > 0 && failed.errors[0].contains("cannot type"),
			'a lint that does not type reports why, got ${failed.errors}');
		expectAnswer("a check of the broken program", request(statePath, Compile(check)), 1);
		write(app, "src/app/Settings.hx", [
			'package app;',
			'',
			'var hits = 0;',
			'',
			'function record():Void',
			'	hits++;',
			''
		]);
		expectAnswer("a check after the fix", request(statePath, Compile(check)), 0);
		agree("the session after the fix", statePath, check, files);

		// The locals of one module follow `@:borrowed` on what another declares, whose text is otherwise the same.
		for (marks in [
			{method: "@:borrowed ", property: "", base: "", borrowed: ["method"]},
			{method: "", property: "@:borrowed ", base: "", borrowed: ["property"]},
			{method: "", property: "", base: "@:borrowed ", borrowed: ["method"]},
			{method: "", property: "", base: "", borrowed: []}
		]) {
			writeOwners(app, marks.method, marks.property, marks.base);
			var label = 'the session after an edit that marks ${marks.borrowed} @:borrowed';
			expectAnswer(label, request(statePath, Compile(check)), 0);
			agree(label, statePath, check, files);
			var lines = lintThrough(statePath, check, "unclosed-disposable", files).lines.join("\n");
			for (name in ["method", "property"])
				expect((!lines.contains('local "$name"')) == (marks.borrowed.contains(name)),
					'$label: got\n$lines');
		}

		// A file outside the session's program is not linted there, nor added to the check's session: the command lints it in a
		// process of its own.
		var outside = Paths.join([base, "Outside.hx"]);
		write(base, "Outside.hx", ['function outside():Int {', '	var never;', '	return 1;', '}', '']);
		var refused = lintThrough(statePath, check, "unbound-local",
			files.concat([{absolute: outside, display: outside}]));
		expectStatus("a lint of a file outside the program", refused.status,
			CompilerServerProtocol.LINT_OUTSIDE_PROGRAM);
		expect(refused.lines.length == 0 && refused.errors.length == 0,
			'a lint not served says nothing, got ${refused.lines.concat(refused.errors)}');
		expectAnswer("a check after a refused lint", request(statePath, Compile(check)), 0);

		// A server started on the query store a check wrote reads the facts its modules were stored with.
		var stored = check.concat(["--build-cache=" + Paths.join([base, "store"])]);
		expectAnswer("a check that writes the query store", request(statePath, Compile(stored)), 0);
		expectAnswer("shutdown", request(statePath, Shutdown), 0);
		var restartedPath = Paths.join([base, "restarted.json"]);
		start(restartedPath);
		agree("a session restored from the query store", restartedPath, stored, files);
		expectAnswer("a check of the restored session", request(restartedPath, Compile(stored)), 0);
		agree("the restored session after its check", restartedPath, stored, files);
		expectAnswer("shutdown of the restarted server", request(restartedPath, Shutdown), 0);

		// As the command does: a check prepares a new session, which keeps no tokens of what it parsed, and the lint reads it.
		var checkedPath = Paths.join([base, "checked.json"]);
		start(checkedPath);
		expectAnswer("the check of a new server", request(checkedPath, Compile(check)), 0);
		agree("a new session a check prepared", checkedPath, check, files);
		expectAnswer("shutdown of the checked server", request(checkedPath, Shutdown), 0);
		println("PASS: a compile server lints a project's files in its check's session, as the one-shot lint does");
	}

	/** A file's `// @lint:off` silences a typed rule in the session as in the one-shot lint, and no other rule. */
	static function turnedOff(statePath:String, check:Array<String>, files:Array<LintedFile>):Void {
		var sources = [for (file in files) HostFiles.readText(file.absolute)];
		for (rule in RULES) {
			for (index in 0...files.length)
				HostFiles.writeText(files[index].absolute, '// @lint:off $rule: a test\n' + sources[index]);
			var alone = TypedLint.find(rule, [for (file in files) file.absolute], "/");
			expect(alone.lines.length == 0 && !alone.failed, '@lint:off $rule, one-shot: ${alone.lines}');
			var served = lintThrough(statePath, check, rule, files);
			expect(served.lines.length == 0, '@lint:off $rule, served: ${served.lines}');
			expectStatus('@lint:off $rule, served', served.status, 0);
		}
		for (index in 0...files.length)
			HostFiles.writeText(files[index].absolute, sources[index]);
		agree("the session once no file turns a rule off", statePath, check, files);
	}

	/** The declarations `Handles` takes handles from, each with the metadata given. */
	static function writeOwners(app:String, method:String, property:String, base:String):Void
		write(app, "src/app/Owners.hx", [
			'package app;',
			'',
			'class Lent implements std.Disposable {',
			'	public function new() {}',
			'	public function dispose():Void {}',
			'}',
			'',
			'class Base {',
			'	final lent = new Lent();',
			'	public function new() {}',
			'	${base}public function method():Lent return lent;',
			'}',
			'',
			'class Owner extends Base {',
			'	${property}public var property(get, never):Lent;',
			'	function get_property():Lent return lent;',
			'	${method}override public function method():Lent return lent;',
			'}',
			''
		]);

	/** Starts a compile server in this process that publishes its state at `statePath`, and waits for it. */
	static function start(statePath:String):Void {
		Thread.spawn("test", () -> cli.CompilerServer.serve(statePath));
		var deadline = Clock.unixTime() + 30;
		while (!HostFiles.exists(statePath) && Clock.unixTime() < deadline)
			Clock.sleep(0.01);
		expect(HostFiles.exists(statePath), "the server must publish its state file");
	}

	/** Each rule through the server agrees with the one-shot lint: its lines, and its status. */
	static function agree(label:String, statePath:String, check:Array<String>, files:Array<LintedFile>):Void
		for (rule in RULES) {
			var expected = TypedLint.find(rule, [for (file in files) file.absolute], "/");
			var displayed = [for (line in expected.lines) displayed(line, files)];
			if (displayed.length == 0)
				throw '$label, $rule: the one-shot lint found nothing, so agreement would prove nothing';
			var served = lintThrough(statePath, check, rule, files);
			if (served.lines.join("\n") != displayed.join("\n"))
				throw '$label, $rule: expected\n${displayed.join("\n")}\ngot\n${served.lines.join("\n")}\nerrors: ${served.errors.join("\n")}';
			expectStatus('$label, $rule', served.status, displayed.length > 0 || expected.failed ? 1 : 0);
		}

	/** A one-shot line names its file by the absolute path it was given; the server's by the display path. */
	static function displayed(line:String, files:Array<LintedFile>):String {
		for (file in files)
			if (line.startsWith(file.absolute + ":"))
				return file.display + line.removePrefix(file.absolute);
		return line;
	}

	static function lintThrough(statePath:String, check:Array<String>, rule:String,
			files:Array<LintedFile>):{
				lines:Array<String>,
				errors:Array<String>,
				status:Int
			} {
		var answer = request(statePath, Lint(check, {rule: rule, files: files}));
		return {lines: answer.messages, errors: answer.diagnostics, status: answer.status};
	}

	static function request(statePath:String, request:CompilerServerRequest):Answer {
		var state = CompilerServerProtocol.decodeState(HostFiles.readText(statePath));
		if (state == null)
			throw "the server's state file does not describe it";
		var socket = TcpStream.connectTo("127.0.0.1", state.port).unwrap();
		socket.setReadTimeout(600).unwrap();
		socket.setWriteTimeout(600).unwrap();
		CompilerServerProtocol.writeRequest(socket, state.token, request);
		var messages:Array<String> = [], diagnostics:Array<String> = [];
		var responses = new CompilerServerResponses(socket);
		while (true)
			switch responses.next() {
				case Message(text):
					messages.push(text);
				case Diagnostics(text):
					diagnostics.push(text);
				case FileDiagnostics(_, _) | QueryAnswer(_):
				case Status(code):
					_ = socket.close();
					return {messages: messages, diagnostics: diagnostics, status: code};
			}
	}

	static function expectStatus(label:String, status:Int, expected:Int):Void
		if (status != expected)
			throw '$label: expected status $expected, got $status';

	static function expectAnswer(label:String, answer:Answer, expected:Int):Void
		if (answer.status != expected)
			throw '$label: expected status $expected, got ${answer.status}\n${answer.messages.join("\n")}\n${answer.diagnostics.join("\n")}';

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;

	static function write(base:String, path:String, lines:Array<String>):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, lines.join("\n"));
	}
}
