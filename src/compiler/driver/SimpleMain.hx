package compiler.driver;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.DiskFiles;
import compiler.core.ErrorStream;
import compiler.core.Paths;
import compiler.modules.ModulePath;
import std.process.Environment;

/** Command-line compiler entry point for producing a complete HashLink module. */
class SimpleMain {
	static function main():Void
		compileRequest(Environment.arguments());

	static function compileRequest(arguments:Array<String>):Void {
		// `--plain` builds as `haxeon build` does: not for live patching, so what nothing reaches is not in the module.
		var plain = arguments.indexOf("--plain") >= 0;
		// The passes and self-checks (`--no-inline`, `--check-reuse`, ...) are this request's alone.
		var options = CompileOptions.fromArguments(arguments);
		arguments = [
			for (argument in arguments)
				if (argument != "--plain" && !CompileOptions.isFlag(argument)) argument
		];
		var sourcePath = arguments.length > 0 ? arguments[0] : "tests/programs/add.hx";
		var outputPath = arguments.length > 1 ? arguments[1] : "out/program.hl";
		var directory = Paths.directory(sourcePath);
		var module = ModulePath.fromFile(Paths.withoutDirectory(sourcePath));
		var compiler = newCompiler(plain, directory, options);
		compiler.update(sourcePath, DiskFiles.readText(sourcePath), module);
		var result = compiler.compile(module);
		// Warnings go to stderr, as `haxeon build` reports them (CompilerDriver).
		compiler.reportWarnings(result.moduleNames, warnings -> for (warning in warnings)
			ErrorStream.write(warning.format() + "\n"));
		DiskFiles.writeBytes(outputPath,
			BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(result.artifact)).toBytes());
		println('compiled $sourcePath -> $outputPath');
	}

	static function newCompiler(plain:Bool, directory:String, options:CompileOptions):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = !plain;
		compiler.options = options;
		// Modules the file refers to are found beside it, as with `-cp .` in Haxe.
		compiler.addSourceRoot(directory == "" ? "." : directory);
		return compiler;
	}

}
