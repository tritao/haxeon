package cli;

import build.Target;
import compiler.backend.BackendTargets;
import compiler.core.Source.SourceFile;
import compiler.core.UsageError;
import compiler.syntax.AstFunctions;
import compiler.syntax.ConditionalCompilation;
import compiler.syntax.Lexer;
import compiler.syntax.Parser;
import haxe.io.Path;
import project.ResolvedProject;
import sys.FileSystem;
import sys.io.File;

/**
 * The entry `haxeon test` builds for a tests project that names none (ADR 0007, section 23): it finds the project's tests,
 * the module-level functions marked `@:test`, and writes a module that runs them with `std.test.TestCommand`, by module and in
 * declaration order.
 */
@:nullSafety(Strict)
class TestEntry {
	/** The module the entry is: a root module, in a source root of its own under the build directory. */
	public static inline final MODULE = "TestEntry";

	/**
	 * Writes the entry of `project`'s tests into `directory`, which it then holds alone, and answers it as a source root.
	 * `defines` are those the command line adds to the build's for `target`. A Wasm module reads no command line, so its
	 * entry runs the tests whose names hold `wasmFilter`. A test that takes an argument or answers a value, or a project with
	 * no test, is a usage error.
	 */
	public static function write(project:ResolvedProject, directory:String, defines:Array<String>, target:Target,
			wasmFilter:String):String {
		var tests = discover(project.rootPackage.sources,
			BackendTargets.defines(target.isWasm() ? target.toString() : "hl").concat(project.manifest.defines)
			.concat(defines));
		if (tests.length == 0)
			throw new UsageError('${project.manifestPath} names no entry and its sources mark no function @:test: add tests, or an entry that runs them');
		// A source root holding the build directory would claim the entry as one of its own modules, under another name.
		var built = Path.addTrailingSlash(Path.normalize(FileSystem.absolutePath(project.buildDirectory)));
		for (root in project.rootPackage.sourceRoots)
			if (StringTools.startsWith(built, Path.addTrailingSlash(Path.normalize(FileSystem.absolutePath(root)))))
				throw new UsageError('${project.manifestPath}: source root $root holds the build directory; keep the tests\' sources in a directory of their own, such as src');
		if (FileSystem.exists(directory))
			for (entry in FileSystem.readDirectory(directory))
				if (!FileSystem.isDirectory(Path.join([directory, entry])))
					FileSystem.deleteFile(Path.join([directory, entry]));
		FileSystem.createDirectory(directory);
		File.saveContent(Path.join([directory, MODULE + ".hx"]), target.isWasm() ? wasmSource(tests,
			wasmFilter) : source(tests));
		return directory;
	}

	/**
	 * The path of each test in `sources`, `package.Module.function`, by file and in declaration order: those a build with
	 * `defines` compiles, as conditional compilation leaves them.
	 */
	public static function discover(sources:Array<String>, defines:Array<String>):Array<String> {
		var tests:Array<String> = [], files = sources.copy(), enabled = ConditionalCompilation.defineMap(defines);
		files.sort(Reflect.compare);
		for (path in files) {
			if (!StringTools.endsWith(path, ".hx"))
				continue;
			var file = new SourceFile(path, File.getContent(path)),
				conditional = ConditionalCompilation.process(file, enabled),
				ast = new Parser(new Lexer(file, conditional.text).tokenizeTable(), null,
					conditional.inactive).parseProgram(),
				module = Path.withoutExtension(Path.withoutDirectory(path)),
				qualified = ast.packageName == null
					|| ast.packageName.length == 0 ? module : ast.packageName + "." + module;
			for (fn in ast.functions) {
				if (!Lambda.exists(fn.metadata ?? [], entry -> entry.name == "test"))
					continue;
				var location = file.lineColumnAt(fn.span.start);
				if (fn.arguments.length != 0)
					throw new UsageError('$path:${location.line}: test "${fn.name}" takes arguments; a test takes none');
				if (!AstFunctions.isInferred(fn.result) && !fn.result.match(VoidType))
					throw new UsageError('$path:${location.line}: test "${fn.name}" answers a value; a test answers nothing');
				tests.push(qualified + "." + fn.name);
			}
		}
		return tests;
	}

	/** The entry module running `tests`, as the command line asks. */
	public static function source(tests:Array<String>):String
		return '// Written by `haxeon test`: the entry of a tests project that names none, running its @:test functions.\n'
			+ 'import std.test.TestCase;\nimport std.test.TestCommand;\n\n'
			+ 'function main():Int\n\treturn TestCommand.main([\n${cases(tests)}\n\t]);\n';

	/** The entry module running those of `tests` whose names hold `filter`, for a Wasm module. */
	public static function wasmSource(tests:Array<String>, filter:String):String {
		var literal = filter.split("\\").join("\\\\").split("\"").join("\\\"");
		return '// Written by `haxeon test`: the entry of a tests project that names none, running its @:test functions.\n'
			+ 'import std.test.TestCase;\nimport std.test.TestRun;\n\n'
			+ 'function main():Int\n\treturn TestRun.run([\n${cases(tests)}\n\t], "$literal");\n';
	}

	static function cases(tests:Array<String>):String
		return [for (test in tests) '\t\tnew TestCase("$test", $test)'].join(",\n");
}
