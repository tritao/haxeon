import compiler.core.Paths;
import compiler.protocol.CompilerServerProtocol;
import compiler.protocol.CompilerServerProtocol.LintedFile;
import compiler.protocol.CompilerServerResponses;
import compiler.service.TypedLintRules;
import lint.LintCompilers;
import lint.TypedLint;
import lint.TypedLint.TypedLintReport;
import platform.HostFiles;
import runtime.SystemRandom;
import std.Exception;
import std.fs.FileTree;
import std.net.TcpStream;
import std.thread.Thread;
import std.time.Clock;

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

	/** The rules asked after each change: one that finds what is in a body, one what its types are, and one what nothing calls. */
	static final CHANGED = ["unbound-local", "no-typedef-mutation", "unreachable"];

	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"),
			"lint-workspace-server-" + SystemRandom.next(0x7fffffff)]);
		try
			test(base)
		catch (error:Exception) {
			_ = FileTree.removeAll(base);
			throw error;
		}
		_ = FileTree.removeAll(base);
		println("PASS: a compile server lints across a workspace's projects with warm compilers, as a cold lint does");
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
			'	return "a/b".utf8Bytes().indexOf("/");',
			'}',
			''
		]);
		write(base, "alone/Script.hx", ['function script():Int {', '	var never;', '	return 1;', '}', '']);
		var workspace = Paths.join([base, "demo.workspace.toml"]);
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
		var state = Paths.join([base, "server.json"]);
		Thread.spawn("test", () -> cli.CompilerServer.serve(state));
		var deadline = Clock.unixTime() + 30;
		while (!HostFiles.exists(state) && Clock.unixTime() < deadline)
			Clock.sleep(0.01);

		agree("a new server", state, base, workspace, names, "Loose.hx:4:", TypedLintRules.PROJECT_LINT_RULES);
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
		HostFiles.deleteFile(Paths.join([base, "mid/src/mid/Added.hx"]));
		names.pop();
		agree("a removed file", state, base, workspace, names, "Loose.hx:5:");

		// An error fails the lint of the projects it reaches, and is gone with its cause.
		write(base, "mid/src/mid/Mover.hx",
			['package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = "one";', '']);
		agree("an error", state, base, workspace, names, "Loose.hx:5:");
		expect(lint(state, "unbound-local", base, names).errors.join("\n").contains("Mover.hx:6:"),
			"the error is reported");
		write(base, "mid/src/mid/Mover.hx",
			['package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = 2;', '']);
		agree("the error fixed", state, base, workspace, names, "Loose.hx:5:");

		calls(state, base, workspace, names);

		// `missing-import` types the projects without one together, and finds the one there is.
		expect(lint(state, "missing-import", base, names).status == 0, "every name is imported");
		write(base, "mid/src/mid/Pair.hx", ['package mid;', '', 'class Pair {}', '', 'class Half {}', '']);
		write(base, "mid/src/mid/Mover.hx", [
			'package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = 2;', '',
			'function half():Null<Half>', '	return null;', ''
		]);
		var missing = lint(state, "missing-import", base, names);
		expect(missing.status == 1 && missing.lines.length == 1
			&& missing.lines[0].startsWith('mid/src/mid/Mover.hx:8: "Half" needs an import'),
			'expected one missing import, got ${missing.lines.concat(missing.errors)}');
		same("a missing import", missing, cold("missing-import", base, names));
		write(base, "mid/src/mid/Mover.hx",
			['package mid;', '', 'import base.Geom;', '', 'function nudge(p:Point):Void', '	p.x = 2;', '']);

		// What does not load is left to the command, which says why.
		var refused = request(state, LintWorkspace({
			rule: "unbound-local",
			stdlib: HostFiles.absolutePath(STDLIB),
			files: null,
			workspace: {file: Paths.join([base, "none.toml"]), paths: [], policy: null}
		}));
		expect(refused.status == CompilerServerProtocol.LINT_OUTSIDE_PROGRAM && refused.lines.length == 0
			&& refused.errors.length == 0,
			'a workspace that is not there is not served, got ${refused.status}');
		expect(request(state, Shutdown).status == 0, "the server ends");
		reuses(base, workspace, names);
		joins(base);
	}

	/**
	 * `unreachable` follows an edit that takes a call away and one that brings it back, also a call that only the unspecialized
	 * body of another project's generic function makes.
	 */
	static function calls(state:String, base:String, workspace:String, names:Array<String>):Void {
		function helper(called:Bool):Void
			write(base, "base/src/base/Helper.hx", [
				'package base;', '', 'interface Named {', '	function label():String;', '}', '', 'class Helper {',
				'	public static function each<T:Named>(items:Array<T>):Int {', '		var total = 0;',
				'		for (item in items)',
				called ? '			total += item.label().byteLength() + once();' : '			total += item.label().byteLength();',
				'		return total;', '	}', '', '	static function once():Int', '		return 1;', '}', ''
			]);
		write(base, "mid/src/mid/Caller.hx", [
			'package mid;', '', 'import base.Helper;', 'import base.Helper.Named;', '', 'class Caller {',
			'	public static function all<T:Named>(items:Array<T>):Int', '		return Helper.each(items);', '}', ''
		]);
		names.push("base/src/base/Helper.hx");
		names.push("mid/src/mid/Caller.hx");
		for (called in [true, false, true]) {
			helper(called);
			var label = called ? "a call" : "a call taken away";
			agree(label, state, base, workspace, names, "Loose.hx:5:");
			var found = lint(state, "unreachable", base, names);
			expect((found.lines.join("\n").contains("base.Helper.once")) == !called,
				'$label: got ${found.lines.join("\n")}');
		}
		for (name in ["mid/src/mid/Caller.hx", "base/src/base/Helper.hx"]) {
			HostFiles.deleteFile(Paths.join([base, name]));
			names.pop();
		}
	}

	/** `missing-import` over files typed together finds what it finds in each alone, whatever stops an analysis of them. */
	static function joins(base:String):Void {
		project(base, "many", []);
		write(base, "many/src/many/Pair.hx", ['package many;', '', 'class Pair {}', '', 'class Half {}', '']);
		write(base, "many/src/many/Clean.hx",
			['package many;', '', 'class Clean {', '	public static function one():Int return 1;', '}', '']);
		write(base, "many/src/many/Wrong.hx",
			['package many;', '', 'class Wrong {', '	public static function one():Int return "one";', '}', '']);
		write(base, "many/src/many/Reader.hx",
			['package many;', '', 'function read():Int', '	return Wrong.one() + Clean.one();', '']);
		write(base, "many/src/many/Body.hx",
			['package many;', '', 'function body():Void {', '	var half = new Half();', '}', '']);
		write(base, "many/src/many/Signature.hx", ['package many;', '', 'function of(half:Half):Void {}', '']);
		write(base, "many/src/many/Lost.hx",
			['package many;', '', 'import many.Nowhere;', '', 'function lost():Void {}', '']);
		write(base, "many/src/many/Syntax.hx", ['package many;', '', 'function broken(:Void {', '']);
		write(base, "many/src/many/User.hx",
			['package many;', '', 'function user():Void', '	Body.body();', '']);
		var all = [
			for (name in ["Body", "Clean", "Lost", "Pair", "Reader", "Signature", "Syntax", "User", "Wrong"])
				'many/src/many/$name.hx'
		];
		for (left in [[], ["Syntax"], ["Syntax", "Lost"], ["Syntax", "Lost", "Signature"], ["Wrong"]]) {
			var names = [for (name in all) if (!left.exists(out -> name.contains('/$out.hx'))) name],
				lines:Array<String> = [],
				errors:Array<String> = [];
			for (name in names) {
				var alone = TypedLint.findFiles("missing-import", filesOf(base, [name]), STDLIB, new LintCompilers());
				for (line in alone.lines)
					lines.push(line);
				for (error in alone.errors ?? [])
					if (errors.indexOf(error) < 0)
						errors.push(error);
			}
			var together = TypedLint.findFiles("missing-import", filesOf(base, names), STDLIB, new LintCompilers()),
				met = (together.errors ?? []).copy();
			// Of a file that is not linted itself, a name that needs an import is an error, and not a finding.
			errors = [
				for (error in errors)
					if (!lines.exists(line -> error.contains("/" + Needed.present(line.splitOnce(": "),
					line).before + ":")))
					error
			];
			std.Comparison.sort(errors);
			std.Comparison.sort(met);
			expect(lines.length > 0 && together.lines.join("\n") == lines.join("\n"),
				'without $left: expected\n${lines.join("\n")}\ngot\n${together.lines.join("\n")}');
			expect(met.join("\n") == errors.join("\n"),
				'without $left: expected the errors\n${errors.join("\n")}\ngot\n${met.join("\n")}');
		}
	}

	/** One rule after another finds the compilers of the first, when every program types. */
	static function reuses(base:String, workspace:String, names:Array<String>):Void {
		var warm = new LintCompilers();
		// `unreachable` types nothing while the files are as they were, those a program embeds included.
		write(base, "top/src/top/Text.hx",
			['package top;', '', 'function text():String', '	return Embed.text("note.txt");', '']);
		for (step in 0...4) {
			if (step == 0 || step == 2)
				write(base, "top/src/top/note.txt", ['note $step']);
			warm.begin();
			var report = TypedLint.findWorkspace("unreachable", workspace, [], base, STDLIB, null, true, warm);
			warm.end();
			expect(report.lines.join("\n") == TypedLint.findWorkspace("unreachable", workspace, [], base,
				STDLIB).lines.join("\n"),
				"a kept answer is a cold lint's");
			expect((warm.recalled > 0) == (step % 2 == 1), 'step $step recalled ${warm.recalled} answers');
		}
		HostFiles.deleteFile(Paths.join([base, "top/src/top/Text.hx"]));
		for (rule in ["unbound-local", "throw-non-exception"]) {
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
				expect(served.lines.join("\n").contains(unbound)
					&& served.lines.join("\n").contains("Script.hx:2:"),
					'$label: expected "$unbound" and Script.hx in\n${served.lines.join("\n")}');
			same('$label, $rule over the workspace', request(state, LintWorkspace({
				rule: rule,
				stdlib: HostFiles.absolutePath(STDLIB),
				files: null,
				workspace: {file: workspace, paths: [], policy: null}
			})), answerOf(TypedLint.findWorkspace(rule, workspace, [], base, STDLIB)));
		}

	static function lint(state:String, rule:String, base:String, names:Array<String>):Answer
		return request(state, LintWorkspace({
			rule: rule,
			stdlib: HostFiles.absolutePath(STDLIB),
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
		return [for (name in names) {absolute: Paths.join([base, name]), display: name}];

	static function same(label:String, served:Answer, expected:Answer):Void {
		expect(served.lines.join("\n") == expected.lines.join("\n"),
			'$label: expected\n${expected.lines.join("\n")}\ngot\n${served.lines.join("\n")}');
		expect(served.errors.join("\n") == expected.errors.join("\n"),
			'$label: expected the errors\n${expected.errors.join("\n")}\ngot\n${served.errors.join("\n")}');
		expect(served.status == expected.status, '$label: expected status ${expected.status}, got ${served.status}');
	}

	static function request(statePath:String, request:CompilerServerRequest):Answer {
		var state = CompilerServerProtocol.decodeState(HostFiles.readText(statePath));
		if (state == null)
			throw new Exception("the server's state file does not describe it");
		var socket = TcpStream.connectTo("127.0.0.1", state.port).unwrap();
		socket.setReadTimeout(600).unwrap();
		socket.setWriteTimeout(600).unwrap();
		CompilerServerProtocol.writeRequest(socket, state.token, request);
		var lines:Array<String> = [], errors:Array<String> = [], responses = new CompilerServerResponses(socket);
		while (true)
			switch responses.next() {
				case Message(text): lines.push(text);
				case Diagnostics(text): errors.push(text);
				case FileDiagnostics(_, _) | QueryAnswer(_):
				case Status(code):
					_ = socket.close();
					return {lines: lines, errors: errors, status: code};
			}
	}

	static function project(base:String, name:String, dependencies:Array<String>):Void
		write(base, '$name/haxeon.toml', [
			'version = 1', 'sourceRoots = ["src"]', 'scopeSourceRoots = false', '', '[package]',
			'name = "$name"', '',
			'[dependencies]'
		].concat([for (dependency in dependencies) '$dependency = { path = "../$dependency" }']).concat(['']));

	static function write(base:String, path:String, lines:Array<String>):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, lines.join("\n"));
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw new Exception(message);
}
