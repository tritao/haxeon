import compiler.driver.CompilerServerProtocol;
import compiler.driver.CompilerServerProtocol.LintedFile;
import compiler.driver.CompilerServerResponses;
import haxe.Exception;
import haxe.io.Path;
import lint.LintCompilers;
import lint.TypedLint;
import lint.TypedLint.TypedLintReport;
import std.fs.FileTree;
import sys.FileSystem;
import sys.io.File;
import sys.net.Host;
import sys.net.Socket;
import sys.thread.Thread;

private typedef Answer = {
	final lines:Array<String>;
	final errors:Array<String>;
	final status:Int;
}

/**
 * A compile server lints across the projects of a workspace (`CompilerServerProtocol.LintWorkspace`) with the compilers the last
 * lint left (`lint.LintCompilers`), and reports what a lint that starts with none does: for one rule after another, after an edit,
 * after a file is added, moved or removed, and around an error. What it cannot lint it leaves to the command's own process.
 */
class LintWorkspaceServerMain {
	static inline final STDLIB = "stdlib";

	/** The rules asked after each change, one that finds what is in a body and one what its types are. */
	static final CHANGED = ["unbound-local", "no-typedef-mutation"];

	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-workspace-server-" + Std.random(0x7fffffff)]);
		try
			test(base)
		catch (error:Exception) {
			_ = FileTree.removeAll(base);
			throw error;
		}
		_ = FileTree.removeAll(base);
		Sys.println("PASS: a compile server lints across a workspace's projects with warm compilers, as a cold lint does");
	}

	static function test(base:String):Void {
		project(base, "base", []);
		project(base, "mid", ["base"]);
		project(base, "top", ["base", "mid"]);
		write(base, "base/src/base/Geom.hx", ['package base;', '', 'typedef Point = {x:Int}', '']);
		write(base, "mid/src/mid/Mover.hx", [
			'package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = 1;', ''
		]);
		write(base, "top/src/top/Clean.hx",
			['package top;', '', 'import mid.Mover;', '', 'function run():Void', '	Mover.nudge({x: 1});', '']);
		write(base, "top/src/top/Loose.hx", [
			'package top;',
			'',
			'function loose():Int {',
			'	var never;',
			'	return "a/b".indexOf("/");',
			'}',
			''
		]);
		write(base, "alone/Script.hx", ['function script():Int {', '	var never;', '	return 1;', '}', '']);
		var workspace = Path.join([base, "demo.workspace.toml"]);
		write(base, "demo.workspace.toml", ['version = 1'].concat([
			for (name in ["base", "mid", "top"])
				'\n[[projects]]\npath = "$name/haxeon.toml"\nname = "$name"'
		]).concat(['']));
		var names = [
			"top/src/top/Loose.hx",
			"base/src/base/Geom.hx",
			"alone/Script.hx",
			"mid/src/mid/Mover.hx",
			"top/src/top/Clean.hx"
		];
		var state = Path.join([base, "server.json"]);
		Thread.create(() -> cli.CompilerServer.serve(state));
		var deadline = Sys.time() + 30;
		while (!FileSystem.exists(state) && Sys.time() < deadline)
			Sys.sleep(0.01);

		agree("a new server", state, base, workspace, names, "Loose.hx:4:", CompilerServerProtocol.LINT_RULES);
		agree("a warm server", state, base, workspace, names, "Loose.hx:4:");

		// The findings of an edited file are read at their new lines, and those of what depends on it are typed again.
		write(base, "top/src/top/Loose.hx",
			['package top;', '', '', 'function loose():Void {', '	var other;', '}', '']);
		agree("an edited file", state, base, workspace, names, "Loose.hx:5:");
		write(base, "base/src/base/Geom.hx",
			[
				'package base;',
				'',
				'class Point {',
				'	public var x:Int;',
				'	public function new(x:Int) this.x = x;',
				'}',
				''
			]);
		write(base, "top/src/top/Clean.hx", [
			'package top;', '', 'import base.Geom;', 'import mid.Mover;', '', 'function run():Void',
			'	Mover.nudge(new Point(1));', ''
		]);
		agree("a type that is no longer a typedef", state, base, workspace, names, "Loose.hx:5:");
		expect(lint(state, "no-typedef-mutation", base, names).lines.length == 0, "nothing mutates a typedef any more");

		// A new file is linted, and one that takes the place of another in its module's name is the one read.
		write(base, "mid/src/mid/Added.hx", ['package mid;', '', 'function added():Void {', '	var fresh;', '}', '']);
		names.push("mid/src/mid/Added.hx");
		agree("an added file", state, base, workspace, names, "Added.hx:4:");
		FileSystem.deleteFile(Path.join([base, "mid/src/mid/Added.hx"]));
		names.pop();
		agree("a removed file", state, base, workspace, names, "Loose.hx:5:");

		// An error fails the lint of the projects it reaches, and is gone with its cause.
		write(base, "mid/src/mid/Mover.hx",
			['package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = "one";', '']);
		agree("an error", state, base, workspace, names, "Loose.hx:5:");
		expect(lint(state, "unbound-local", base, names).errors.join("\n").indexOf("Mover.hx:6:") >= 0,
			"the error is reported");
		write(base, "mid/src/mid/Mover.hx",
			['package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = 2;', '']);
		agree("the error fixed", state, base, workspace, names, "Loose.hx:5:");

		// `missing-import` types the projects without one together, and finds the one there is.
		expect(lint(state, "missing-import", base, names).status == 0, "every name is imported");
		write(base, "mid/src/mid/Pair.hx", ['package mid;', '', 'class Pair {}', '', 'class Half {}', '']);
		write(base, "mid/src/mid/Mover.hx", [
			'package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = 2;', '',
			'function half():Null<Half>', '	return null;', ''
		]);
		var missing = lint(state, "missing-import", base, names);
		expect(missing.status == 1 && missing.lines.length == 1
			&& missing.lines[0].indexOf('mid/src/mid/Mover.hx:8: "Half" needs an import') == 0,
			'expected one missing import, got ${missing.lines.concat(missing.errors)}');
		same("a missing import", missing, cold("missing-import", base, names));
		write(base, "mid/src/mid/Mover.hx",
			['package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = 2;', '']);

		// What does not load is left to the command, which says why.
		var refused = request(state, LintWorkspace({
			rule: "unbound-local",
			stdlib: FileSystem.absolutePath(STDLIB),
			files: null,
			workspace: {file: Path.join([base, "none.toml"]), paths: [], policy: null}
		}));
		expect(refused.status == CompilerServerProtocol.LINT_OUTSIDE_PROGRAM && refused.lines.length == 0
			&& refused.errors.length == 0,
			'a workspace that is not there is not served, got ${refused.status}');
		expect(request(state, Shutdown).status == 0, "the server ends");
		reuses(base, names);
	}

	/** One rule after another finds the compilers of the first, when every program types. */
	static function reuses(base:String, names:Array<String>):Void {
		var warm = new LintCompilers();
		for (rule in ["unbound-local", "integer-text"]) {
			warm.begin();
			TypedLint.findFiles(rule, filesOf(base, names), STDLIB, warm);
			warm.end();
			expect(rule == "unbound-local" ? warm.made > 0 : warm.made == 0 && warm.reused > 0,
				'$rule made ${warm.made} compilers and reused ${warm.reused}');
		}
	}

	/** Each rule the server lints reports what a cold lint does, over the files and over the workspace's projects. */
	static function agree(label:String, state:String, base:String, workspace:String, names:Array<String>,
			unbound:String, ?rules:Array<String>):Void
		for (rule in rules ?? CHANGED) {
			var served = lint(state, rule, base, names);
			same('$label, $rule', served, cold(rule, base, names));
			if (rule == "unbound-local")
				expect(served.lines.join("\n").indexOf(unbound) >= 0
					&& served.lines.join("\n").indexOf("Script.hx:2:") >= 0,
					'$label: expected "$unbound" and Script.hx in\n${served.lines.join("\n")}');
			same('$label, $rule over the workspace', request(state, LintWorkspace({
				rule: rule,
				stdlib: FileSystem.absolutePath(STDLIB),
				files: null,
				workspace: {file: workspace, paths: [], policy: null}
			})), answerOf(TypedLint.findWorkspace(rule, workspace, [], base, STDLIB)));
		}

	static function lint(state:String, rule:String, base:String, names:Array<String>):Answer
		return request(state, LintWorkspace({
			rule: rule,
			stdlib: FileSystem.absolutePath(STDLIB),
			files: filesOf(base, names),
			workspace: null
		}));

	static function cold(rule:String, base:String, names:Array<String>):Answer
		return answerOf(TypedLint.findFiles(rule, filesOf(base, names), STDLIB));

	static function answerOf(report:TypedLintReport):Answer
		return {
			lines: report.lines,
			errors: report.errors ?? [],
			status: report.lines.length > 0 || report.failed ? 1 : 0
		};

	static function filesOf(base:String, names:Array<String>):Array<LintedFile>
		return [for (name in names) {absolute: Path.join([base, name]), display: name}];

	static function same(label:String, served:Answer, expected:Answer):Void {
		expect(served.lines.join("\n") == expected.lines.join("\n"),
			'$label: expected\n${expected.lines.join("\n")}\ngot\n${served.lines.join("\n")}');
		expect(served.errors.join("\n") == expected.errors.join("\n"),
			'$label: expected the errors\n${expected.errors.join("\n")}\ngot\n${served.errors.join("\n")}');
		expect(served.status == expected.status, '$label: expected status ${expected.status}, got ${served.status}');
	}

	static function request(statePath:String, request:CompilerServerRequest):Answer {
		var state = CompilerServerProtocol.decodeState(File.getContent(statePath));
		if (state == null)
			throw new Exception("the server's state file does not describe it");
		var socket = new Socket();
		socket.connect(new Host("127.0.0.1"), state.port);
		socket.setTimeout(600);
		CompilerServerProtocol.writeRequest(socket.output, state.token, request);
		var lines:Array<String> = [], errors:Array<String> = [], responses = new CompilerServerResponses(socket.input);
		while (true)
			switch responses.next() {
				case Message(text): lines.push(text);
				case Diagnostics(text): errors.push(text);
				case FileDiagnostics(_, _) | QueryAnswer(_):
				case Status(code):
					socket.close();
					return {lines: lines, errors: errors, status: code};
			}
	}

	static function project(base:String, name:String, dependencies:Array<String>):Void
		write(base, '$name/haxeon.toml', [
			'version = 1', 'sourceRoots = ["src"]', 'scopeSourceRoots = false', '', '[package]', 'name = "$name"', '',
			'[dependencies]'
		].concat([for (dependency in dependencies) '$dependency = { path = "../$dependency" }']).concat(['']));

	static function write(base:String, path:String, lines:Array<String>):Void {
		var full = Path.join([base, path]);
		FileSystem.createDirectory(Path.directory(full));
		File.saveContent(full, lines.join("\n"));
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw new Exception(message);
}
