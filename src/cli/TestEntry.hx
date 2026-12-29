package cli;

import compiler.backend.BackendTargets;
import compiler.core.Paths;
import compiler.core.Source.SourceFile;
import compiler.core.UsageError;
import compiler.syntax.Ast.AstMetadata;
import compiler.syntax.Ast.AstType;
import compiler.syntax.AstFunctions;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import platform.Target;
import project.ResolvedProject;
import sys.FileSystem;
import sys.io.File;

/** Metadata and signature discovered for a `@:test` module function. */
typedef DiscoveredTest = {
	final qualifiedName:String;
	final displayName:String;
	final returnsResult:Bool;
	final skipReason:Null<String>;
	final timeoutMs:Null<Int>;
}

/**
 * The entry `haxeon test` builds for a tests project that names none (ADR 0007, section 23): it finds the project's tests,
 * the module-level functions marked `@:test`, and writes a module that runs them with `std.test.TestCommand`, by module and in
 * declaration order.
 */
class TestEntry {
	/** The module the entry is: a root module, in a source root of its own under the build directory. */
	public static inline final MODULE = "TestEntry";

	/**
	 * Writes the entry of `project`'s tests into `directory`, which it then holds alone, and answers it as a source root.
	 * `defines` are those the command line adds to the build's for `target`. A Wasm module reads no command line, so its
	 * entry runs the tests whose names hold `wasmFilter`. A test that takes an argument or answers a value other than
	 * `Void` / `Result<Void, E>`, or a project with no test, is a usage error.
	 */
	public static function write(project:ResolvedProject, directory:String, defines:Array<String>, target:Target,
			wasmFilter:String):String {
		var tests = discoverFor(project, defines, target);
		if (tests.length == 0)
			throw new UsageError('${project.manifestPath} names no entry and its sources mark no function @:test: add tests, or an entry that runs them');
		return writeDiscovered(project, directory, tests, target, wasmFilter);
	}

	/**
	 * Like `write`, for callers that tolerate entry-less non-test packages (such as `haxeon workspace check`): returns null
	 * instead of throwing when no `@:test` function is discovered.
	 */
	public static function writeIfAny(project:ResolvedProject, directory:String, defines:Array<String>, target:Target,
			wasmFilter:String):Null<String> {
		var tests = discoverFor(project, defines, target);
		if (tests.length == 0)
			return null;
		return writeDiscovered(project, directory, tests, target, wasmFilter);
	}

	static function discoverFor(project:ResolvedProject, defines:Array<String>, target:Target):Array<DiscoveredTest>
		return discover(project.rootPackage.sources,
			BackendTargets.defines(target.isWasm() ? target.toString() : "hl").concat(project.manifest.defines)
			.concat(defines));

	static function writeDiscovered(project:ResolvedProject, directory:String, tests:Array<DiscoveredTest>,
			target:Target, wasmFilter:String):String {
		// A source root holding the build directory would claim the entry as one of its own modules, under another name.
		var built = Paths.addTrailingSlash(Paths.normalize(FileSystem.absolutePath(project.buildDirectory)));
		for (root in project.rootPackage.sourceRoots)
			if (StringTools.startsWith(built, Paths.addTrailingSlash(Paths.normalize(FileSystem.absolutePath(root)))))
				throw new UsageError('${project.manifestPath}: source root $root holds the build directory; keep the tests\' sources in a directory of their own, such as src');
		var entryPath = Paths.join([directory, MODULE + ".hx"]),
			content = target.isWasm() ? wasmSource(tests, wasmFilter) : source(tests);
		if (FileSystem.exists(directory))
			for (entry in FileSystem.readDirectory(directory)) {
				var full = Paths.join([directory, entry]);
				if (!FileSystem.isDirectory(full) && entry != MODULE + ".hx")
					FileSystem.deleteFile(full);
			}
			else
				FileSystem.createDirectory(directory);
		if (!FileSystem.exists(entryPath) || File.getContent(entryPath) != content)
			File.saveContent(entryPath, content);
		return directory;
	}

	/**
	 * Each `@:test` function in `sources`, by file and in declaration order: those a build with
	 * `defines` compiles, as conditional compilation leaves them.
	 */
	public static function discover(sources:Array<String>, defines:Array<String>):Array<DiscoveredTest> {
		var tests:Array<DiscoveredTest> = [],
			files = sources.copy(),
			enabled = ConditionalCompilation.defineMap(defines);
		files.sort(Reflect.compare);
		for (path in files) {
			if (!StringTools.endsWith(path, ".hx"))
				continue;
			var file = new SourceFile(path, File.getContent(path)),
				conditional = ConditionalCompilation.process(file, enabled),
				ast = new Parser(new Lexer(file, conditional.text).tokenizeTable(), null,
					conditional.inactive).parseProgram(),
				module = Paths.withoutExtension(Paths.withoutDirectory(path)),
				qualified = (ast.packageName == null
					|| ast.packageName.isEmpty()) ? module : ast.packageName + "." + module;
			for (fn in ast.functions) {
				var meta = Lambda.find(fn.metadata ?? [], entry -> entry.name == "test");
				if (meta == null)
					continue;
				var location = file.lineColumnAt(fn.span.start);
				if (fn.arguments.length != 0)
					throw new UsageError('$path:${location.line}: test "${fn.name}" takes arguments; a test takes none');
				var returnsResult = isResultReturn(fn.result);
				if (!AstFunctions.isInferred(fn.result) && !fn.result.match(VoidType) && !returnsResult)
					throw new UsageError('$path:${location.line}: test "${fn.name}" answers a value; a test answers nothing or Result<Void, E>');
				var qualifiedName = qualified + "." + fn.name;
				var parsed = parseTestMetadata(meta, path, location.line, fn.name, qualifiedName);
				tests.push({
					qualifiedName: qualifiedName,
					displayName: parsed.displayName,
					returnsResult: returnsResult,
					skipReason: parsed.skipReason,
					timeoutMs: parsed.timeoutMs
				});
			}
		}
		return tests;
	}

	static function isResultReturn(type:AstType):Bool
		return switch type {
			case AppliedType(name, arguments) if ((name == "Result" || StringTools.endsWith(name, ".Result"))
				&& arguments.length == 2 && arguments[0].match(VoidType)):
				true;
			default:
				false;
		};

	static function parseTestMetadata(meta:AstMetadata, path:String, line:Int, fnName:String,
			defaultName:String):{
				displayName:String,
				skipReason:Null<String>,
				timeoutMs:Null<Int>
			} {
		var displayName = defaultName,
			hasCustomName = false,
			skipReason:Null<String> = null,
			timeoutMs:Null<Int> = null;
		for (arg in meta.arguments) {
			switch arg {
				case StringLiteral(name, _):
					if (hasCustomName)
						throw new UsageError('$path:$line: test "$fnName" has more than one name in @:test(...)');
					if (name.isEmpty())
						throw new UsageError('$path:$line: test "$fnName" has an empty name in @:test(...)');
					displayName = name;
					hasCustomName = true;
				case Variable("skip", _, _):
					if (skipReason != null)
						throw new UsageError('$path:$line: test "$fnName" specifies skip more than once in @:test(...)');
					skipReason = "";
				case AssignmentValue(Assignment(key, value, _, compound, _), _) if (compound != true):
					switch key {
						case "skip":
							if (skipReason != null)
								throw new UsageError('$path:$line: test "$fnName" specifies skip more than once in @:test(...)');
							switch value {
								case StringLiteral(reason, _):
									skipReason = reason;
								case BoolLiteral(true, _):
									skipReason = "";
								case BoolLiteral(false, _):
								default:
									throw new UsageError('$path:$line: test "$fnName": @:test(skip = ...) expects a string reason or boolean');
							}
						case "timeout":
							if (timeoutMs != null)
								throw new UsageError('$path:$line: test "$fnName" specifies timeout more than once in @:test(...)');
							switch value {
								case IntegerLiteral(ms, _) if (ms > 0):
									timeoutMs = ms;
								default:
									throw new UsageError('$path:$line: test "$fnName": @:test(timeout = ...) expects a positive integer number of milliseconds');
							}
						default:
							throw new UsageError('$path:$line: test "$fnName": unknown @:test option "$key"; expected a name string, skip, or timeout');
					}
				default:
					throw new UsageError('$path:$line: test "$fnName": invalid @:test argument; expected a name string, skip, skip = "reason", or timeout = ms');
			}
		}
		return {displayName: displayName, skipReason: skipReason, timeoutMs: timeoutMs};
	}

	/** The entry module running `tests`, as the command line asks. */
	public static function source(tests:Array<DiscoveredTest>):String {
		var expectImport = Lambda.exists(tests, test -> test.returnsResult) ? 'import std.test.Expect;\n' : '';
		return '// Written by `haxeon test`: the entry of a tests project that names none, running its @:test functions.\n'
			+ expectImport
			+ 'import std.test.TestCase;\nimport std.test.TestCommand;\n\n'
			+ 'function main():Int\n\treturn TestCommand.main([\n${cases(tests)}\n\t]);\n';
	}

	/** The entry module running those of `tests` whose names hold `filter`, for a Wasm module. */
	public static function wasmSource(tests:Array<DiscoveredTest>, filter:String):String {
		var expectImport = Lambda.exists(tests, test -> test.returnsResult) ? 'import std.test.Expect;\n' : '';
		var literal = escapeString(filter);
		return '// Written by `haxeon test`: the entry of a tests project that names none, running its @:test functions.\n'
			+ expectImport
			+ 'import std.test.TestCase;\nimport std.test.TestRun;\n\n'
			+ 'function main():Int\n\treturn TestRun.run([\n${cases(tests)}\n\t], "$literal");\n';
	}

	static function cases(tests:Array<DiscoveredTest>):String
		return [for (test in tests) caseExpr(test)].join(",\n");

	static function caseExpr(test:DiscoveredTest):String {
		var nameLiteral = '"' + escapeString(test.displayName) + '"';
		var runner = test.returnsResult
			? "() -> switch " + test.qualifiedName
			+ "() { case Ok(_): case Err(e): Expect.fail('test returned Err($e)', null); }"
			: test.qualifiedName;
		var skipReason = test.skipReason;
		var timeoutMs = test.timeoutMs;
		if (skipReason == null && timeoutMs == null)
			return '\t\tnew TestCase($nameLiteral, $runner)';
		if (skipReason != null && timeoutMs == null)
			return '\t\tnew TestCase($nameLiteral, $runner, "${escapeString(skipReason)}")';
		var skipArg = skipReason == null ? "null" : '"' + escapeString(skipReason) + '"';
		return '\t\tnew TestCase($nameLiteral, $runner, $skipArg, $timeoutMs)';
	}

	static function escapeString(value:String):String
		return value.split("\\").join("\\\\").split("\"").join("\\\"").split("\n").join("\\n").split("\r").join("\\r");
}
