import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Diagnostic;

/**
 * `haxeon check` reports what `haxeon build` reports: the same errors and warnings, from a fresh compiler and from one that ran the
 * other first, as a compile server does. A check runs the build's frontend without the semantic models an editor reads, so the
 * editor's analysis is held to the same diagnostics too.
 */
class CheckBuildParityMain {
	/** Each program, and what a build reports of it: whether it fails, then where and with what code, one diagnostic a line. */
	static final programs:Array<{name:String, files:Map<String, String>, expected:Array<String>}> = [{
		name: "clean",
		expected: ["ok"],
		files: [
			"Main.hx" => "function main():Int return Helper.value();",
			"Helper.hx" => "class Helper { public static function value():Int return 42; }"
		]
	},
		{
			name: "warnings",
			expected: ["ok", "Helper.hx:1:80: W1001", "Main.hx:1:51: W1001"],
			files: [
				"Main.hx" => 'function main():Int { var m = ["a" => 40]; return m.get("a") + Helper.value(); }',
				"Helper.hx"
					=> 'class Helper { public static function value():Int { var m = ["b" => 2]; return m.get("b"); } }'
			]
		},
		{
			name: "errors in several bodies and modules",
			expected: [
				"failed",
				"Helper.hx:2:24: E1005",
				"Helper.hx:3:54: E1002",
				"Main.hx:1:36: E1002",
				"Main.hx:2:29: E1003"
			],
			files: [
				"Main.hx"
					=> 'function main():Int { var x:Bool = 5; return Helper.value() + other(); }\nfunction other():Int return "no";',
				"Helper.hx"
					=> 'class Helper {\n\tpublic static var c = missingThing + 1;\n\tpublic static function value():Int { var s:String = 1; return 2; }\n}'
			]
		},
		{
	// A class's copy of a default is written in the interface's file: its warning is that module's, also in a build after a
	// check, which does not type the copy again.
	name: "interface default bodies",
		expected: ["ok", "Measured.hx:3:57: W1001"],
		files: [
			"Main.hx"
				=> 'class Ruler implements Measured {\n\tpublic function new() {}\n\tpublic function size():Int return 10;\n}\nfunction main():Int return new Ruler().twice();',
			"Measured.hx"
				=> 'interface Measured {\n\tfunction size():Int;\n\tfunction twice():Int { var m = ["a" => size()]; return m.get("a") * 2; }\n}'
		]},
		{
			name: "an error in an interface default body",
			expected: ["failed", "Measured.hx:3:40: E1002"],
			files: [
				"Main.hx"
					=> 'class Ruler implements Measured {\n\tpublic function new() {}\n\tpublic function size():Int return 10;\n}\nfunction main():Int return new Ruler().twice();',
				"Measured.hx"
					=> 'interface Measured {\n\tfunction size():Int;\n\tfunction twice():Int { var s:String = size(); return 2; }\n}'
			]
		},
		{
			name: "syntax error",
			expected: ["failed", "Main.hx:1:34: E0002"],
			files: ["Main.hx" => "function main():Int { return 1 + ; }"]
		},
		{
			name: "no entry point",
			expected: ["failed", "Main.hx:1:1: E1000"],
			files: ["Main.hx" => "function helper():Int return 1;"]
		},
		{
	// Only the optimized code shows it (`compiler.compilation.NoGcCheck`): the value of a recursive enum stays an object.
	name: "an island the optimizer leaves an object in",
		expected: ["failed", "Lists.hx:3:57: E1038"],
		files: [
			"Main.hx"
				=> 'function main():Int return switch Lists.f(End) { case Cons(at, _): at; case End: 0; };',
			"Lists.hx"
				=> 'enum List { End; Cons(value:Int, next:List); }\nclass Lists {\n\t@:noGc public static function f(tail:List):List return Cons(1, tail);\n}'
		]},
		{
	// A build compiles only what its entry reaches, so its check says nothing of the rest.
	name: "an island nothing calls",
		expected: ["ok"],
		files: [
			"Main.hx" => 'import Lists;\nfunction main():Int return Lists.one();',
			"Lists.hx"
				=> 'enum List { End; Cons(value:Int, next:List); }\nclass Lists {\n\t@:noGc public static function f(tail:List):List return Cons(1, tail);\n\t@:noGc public static function one():Int return 1;\n}'
		]}];

	static function main():Void {
		for (program in programs) {
			var build = outcome(fresh(program.files), Build),
				check = outcome(fresh(program.files), Check),
				editor = outcome(fresh(program.files), Editor);
			var lines = build.split("\n").filter(line -> line != "");
			if (lines.length != program.expected.length
				|| [for (index in 0...lines.length) if (!StringTools.startsWith(lines[index], program.expected[index]))
				index].length > 0)
				throw '${program.name}: the build reported\n$build\nnot\n${program.expected.join("\n")}';
			expectSame(program.name, "check", build, check);
			expectSame(program.name, "the editor's analysis", build, editor);
			// One compiler that checks, builds and checks again, as a compile server is asked.
			var session = fresh(program.files);
			expectSame(program.name, "a first check in a session", build, outcome(session, Check));
			expectSame(program.name, "a build after a check", build, outcome(session, Build));
			expectSame(program.name, "a check after a build", build, outcome(session, Check));
		}
		Sys.println("PASS: check, build and the editor's analysis report the same diagnostics, fresh and in one session");
	}

	static function fresh(files:Map<String, String>):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)]});
		var names = [for (name in files.keys()) name];
		names.sort(Reflect.compare);
		for (name in names)
			compiler.update(name, files.get(name));
		return compiler;
	}

	/** What a request reports, as the driver reports it: the failure's diagnostics, or the warnings of the modules it typed. */
	static function outcome(compiler:Compiler, request:Request):String {
		try {
			var modules = switch request {
				case Build: compiler.compile("Main", null, false).moduleNames;
				case Check: compiler.analyze("Main", null,
					{requireEntry: true, indexSemantics: false, auditsNoGc: true}).moduleNames;
				case Editor: compiler.analyze("Main", null, {requireEntry: true, auditsNoGc: true}).moduleNames;
			};
			return "ok\n" + describe(compiler.warnings(modules));
		} catch (error:CompileError)
			return "failed\n" + describe(error.diagnostics);
	}

	static function describe(diagnostics:Array<Diagnostic>):String
		return [for (diagnostic in diagnostics) diagnostic.format()].join("\n");

	static function expectSame(program:String, label:String, build:String, other:String):Void
		if (other != build)
			throw '$program: $label reported\n$other\nbut the build reported\n$build';
}

private enum Request {
	Build;
	Check;
	Editor;
}
