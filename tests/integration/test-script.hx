#!/usr/bin/env haxeon
/**
 * `haxeon script.hx` (cli.ScriptRun): a script builds quietly and runs with its arguments, its exit status, a dashed file name, the caller's
 * working directory and the modules beside it; a sibling that does not compile is not built; a compile error goes to
 * standard error and fails the run; a script in a package's folders traces the package path; and, outside Windows, a `#!/usr/bin/env haxeon` script runs as a program.
 */
import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.json.JsonValue;
import std.process.Environment;
import std.process.OperatingSystem;
import std.script.Script;

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap(),
		work = root.join("out/test-haxeon-script").toString();
	Files.removeTree(work).unwrap();
	Files.createDirectory('$work/caller').unwrap();
	// Scripts get a cache of their own, so this test never reuses or disturbs the user's.
	var cache = '$work/cache', env = ["HAXEON_SCRIPT_CACHE" => cache];
	Files.writeText('$work/say-hello.hx',
		"#!/usr/bin/env haxeon\nfunction main():Int {\n\tvar arguments = std.process.Environment.arguments();\n\tprintln(\"hello \" + arguments.join(\",\") + \" \" + Helper.twice(21) + \" \" + std.fs.Files.readText(\"note.txt\").unwrap());\n\treturn arguments.length;\n}\n")
		.unwrap();
	Files.writeText('$work/Helper.hx',
		"class Helper {\n\tpublic static function twice(n:Int):Int return n * 2;\n}\n").unwrap();
	Files.writeText('$work/broken.hx', "function main() { this does not compile }\n").unwrap();
	Files.writeText('$work/mistyped.hx', "function main() {\n\tvar x:Int = \"text\";\n}\n").unwrap();
	Files.writeText('$work/caller/note.txt', "from-the-caller").unwrap();

	var log = '$work/greet.log',
		status = Script.run(Script.haxeon(), ["../say-hello.hx", "a", "b"], {
			cwd: '$work/caller',
			env: env,
			log: log
		}),
		output = Files.readText(log).unwrap();
	if (status != 2 || output != "hello a,b 42 from-the-caller\n")
		Script.fail('FAIL: the script printed ${Json.print(JsonValue.Text(output))} and exited with $status, expected only its line and 2');

	var mistyped = '$work/mistyped.log';
	status = Script.run(Script.haxeon(), ['$work/mistyped.hx'], {env: env, log: mistyped});
	if (status == 0 || Files.readText(mistyped).unwrap().indexOf("mistyped.hx:2:") < 0)
		Script.fail('FAIL: a script that does not compile exited with $status; its log:\n${Files.readText(mistyped).unwrap()}');

	checkTopLevelStatements(work, env);

	// A script that declares a package and lives in its folders is rooted where the package starts, as a project is, so its
	// positions carry the package path.
	Files.createDirectory('$work/tool/b').unwrap();
	Files.writeText('$work/tool/b/Main.hx',
		"package b;\n\nfunction main() {\n\ttrace(\"traced\");\n}\n").unwrap();
	var packaged = '$work/packaged.log';
	status = Script.run(Script.haxeon(), ['$work/tool/b/Main.hx'], {env: env, log: packaged});
	if (status != 0 || Files.readText(packaged).unwrap() != "b/Main.hx:4: traced\n")
		Script.fail('FAIL: a script in package b printed ${Json.print(JsonValue.Text(Files.readText(packaged).unwrap()))} and exited with $status, expected its trace at b/Main.hx');

	if (Environment.operatingSystem() != Windows) {
		Script.check("chmod", ["+x", '$work/say-hello.hx']);
		var path = (Path.of(Script.haxeon()).parent() ?? Path.of(".")).toString() + ":"
			+ (Environment.variable("PATH") ?? ""),
			directLog = '$work/direct.log',
			directStatus = Script.run('$work/say-hello.hx', ["direct"], {
				cwd: '$work/caller',
				env: ["HAXEON_SCRIPT_CACHE" => cache, "PATH" => path],
				log: directLog
			}),
			direct = Files.readText(directLog).unwrap();
		if (directStatus != 1 || direct != "hello direct 42 from-the-caller\n")
			Script.fail('FAIL: running the script through its #! line printed ${Json.print(JsonValue.Text(direct))} and exited with $directStatus');
	}
	println("PASS: a script runs with its arguments, status, caller's directory and neighbours; a compile error fails it quietly");
}

function checkTopLevelStatements(work:String, env:Map<String, String>):Void {
	var source = '$work/Statements.hx',
		log = '$work/statements.log';
	Files.writeText(source,
		'#!/usr/bin/env haxeon
import std.fs.Path;

final who = std.process.Environment.arguments().join(",");
var count = 0, multiplier = 2;
for (i in 0...2)
	count += i;
println(greet(who) + " " + Later.multiply(count, multiplier));
trace("traced");

function greet(name:String):String
	return "hello " + Path.of(name).name();

class Later {
	public static function multiply(n:Int, multiplier:Int):Int return n * multiplier;
}
')
		.unwrap();
	var status = Script.run(Script.haxeon(), ["run", source, "a", "b"], {env: env, log: log}),
		output = Files.readText(log).unwrap();
	if (status != 0 || output != "hello a,b 2\nStatements.hx:9: traced\n")
		Script.fail('FAIL: top-level statements exited with $status; their output:\n$output');

	Files.writeText(source, "#!/usr/bin/env haxeon\nprintln(1);\nfinal invalid:Int = \"text\";\n").unwrap();
	checkScriptError([source], env, log, "Statements.hx:3:");
	Files.writeText(source, "function main() {}\nprintln(1);\n").unwrap();
	checkScriptError([source], env, log, "A script cannot declare main and also contain top-level statements");
	Files.writeText(source, "class Statements { static function main() {} }\nprintln(1);\n").unwrap();
	checkScriptError([source], env, log, "A script cannot declare main and also contain top-level statements");

	Files.writeText(source, "final value = 42;\nfunction main() println(value);\n").unwrap();
	status = Script.run(Script.haxeon(), [source], {env: env, log: log});
	if (status != 0 || Files.readText(log).unwrap() != "42\n")
		Script.fail('FAIL: an explicit main with module fields exited with $status; its output:\n${Files.readText(log).unwrap()}');

	Files.writeText(source,
		"var count = 40;\nprivate final step = 2;\nfinal var add = () -> count += step;\n"
		+ "class Statements { static function main() println(add()); }\n").unwrap();
	status = Script.run(Script.haxeon(), [source], {env: env, log: log});
	if (status != 0 || Files.readText(log).unwrap() != "42\n")
		Script.fail('FAIL: a static main with module fields exited with $status; its output:\n${Files.readText(log).unwrap()}');

	Files.writeText(source, "println(1);\n").unwrap();
	var hxml = '$work/normal.hxml';
	Files.writeText(hxml, '-cp $work\n-main Statements\n--no-output\n').unwrap();
	checkScriptError([hxml], env, log, "Expected Function, got Identifier");

	Files.writeText('$work/Imported.hx', "class Imported {}\nprintln(1);\n").unwrap();
	Files.writeText(source, "import Imported;\nprintln(1);\n").unwrap();
	checkScriptError([source], env, log, "Expected Function, got Identifier");
}

function checkScriptError(arguments:Array<String>, env:Map<String, String>, log:String, expected:String):Void {
	var status = Script.run(Script.haxeon(), arguments, {env: env, log: log}),
		output = Files.readText(log).unwrap();
	if (status == 0 || output.indexOf(expected) < 0)
		Script.fail('FAIL: expected "$expected", got status $status and output:\n$output');
}
