import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;

/**
 * `// @lint:off` silences a typed rule in `haxeon lint` as it does in the editor: over files, over a workspace's projects
 * (`TypedLint.findFiles` and `findWorkspace`), for `unreachable`, and in what `--fix` writes.
 */
class LintOffTypedMain {
	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "lint-off-typed-" + SystemRandom.next(0x7fffffff)]),
			workspace = Paths.join([base, "haxeon.workspace.toml"]),
			path = Paths.join([base, "app/src/app/Main.hx"]),
			stdlib = HostFiles.absolutePath("stdlib");
		write(base, "haxeon.workspace.toml", ['version = 1', 'members = ["app"]', '']);
		write(base, "app/haxeon.toml",
			['version = 1', 'entry = "app.Main"', 'sourceRoots = ["src"]', '', '[package]', 'name = "app"', '']);
		var lines = [
			'package app;',
			'',
			'function never():Void {}',
			'',
			'function main() {',
			'	if (std.process.Environment.arguments().length > 3)',
			'		throw 7;',
			'}',
			''
		];
		write(base, "app/src/app/Main.hx", lines);
		var source = HostFiles.readText(path);

		function typedRules(rule:String, files:Array<String>, fix:Bool):Int
			return TypedLint.run(rule, files, base, stdlib, fix);
		function workspaceRules(rule:String, file:String, filters:Array<String>, policy:Null<String>):Int
			return TypedLint.runWorkspace(rule, file, filters, base, stdlib, policy);
		function lint(arguments:Array<String>):Int
			return LintCommand.run(arguments, stdlib, typedRules, workspaceRules);

		for (rule in ["throw-non-exception", "unreachable"]) {
			HostFiles.writeText(path, source);
			expect(TypedLint.find(rule, [path], base, stdlib).lines.length == 1, '$rule must find something');
			expect(lint(["--only", rule, path]) == 1, 'haxeon lint --only $rule');
			for (directive in [rule, "correctness"]) {
				HostFiles.writeText(path, '// @lint:off $directive: a test\n' + source);
				var label = '@lint:off $directive, $rule';
				expect(TypedLint.find(rule, [path], base, stdlib).lines.length == 0, '$label: one-shot');
				expect(TypedLint.findFiles(rule, [{absolute: path, display: path}], stdlib).lines.length == 0,
					'$label: files of projects');
				expect(TypedLint.findWorkspace(rule, workspace, [], base, stdlib).lines.length == 0,
					'$label: workspace');
				expect(lint(["--only", rule, path]) == 0, '$label: haxeon lint');
				expect(lint(["--only", rule, "--workspace", workspace]) == 0, '$label: haxeon lint --workspace');
			}
		}

		// `missing-import` neither reports the name nor adds the import.
		write(base, "app/src/app/Other.hx",
			['package app;', '', 'class Other {}', '', 'class Declared {', '	public function new() {}', '}', '']);
		var missing =
			'// @lint:off missing-import\npackage app;\n\nfunction main() {\n\tvar declared:Null<Declared> = null;\n\ttrace(declared);\n}\n';
		HostFiles.writeText(path, missing);
		expect(TypedLint.find("missing-import", [path], base, stdlib).lines.length == 0, "@lint:off missing-import");
		expect(lint(["--fix", "--only", "missing-import", path]) == 0 && HostFiles.readText(path) == missing,
			"--fix imports into a file that turns missing-import off");
		var on = missing.splitOnce("\n")?.after ?? missing;
		HostFiles.writeText(path, on);
		expect(TypedLint.find("missing-import", [path], base, stdlib).lines.length == 1,
			"missing-import must find something");

		println("PASS: // @lint:off silences typed lint rules in haxeon lint");
	}

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw message;

	static function write(base:String, path:String, lines:Array<String>):Void {
		var full = Paths.join([base, path]);
		HostFiles.createDirectory(Paths.directory(full));
		HostFiles.writeText(full, lines.join("\n"));
	}
}
