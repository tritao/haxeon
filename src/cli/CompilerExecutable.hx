package cli;

import std.process.Environment;
import build.AotCompiler;
import build.HashLinkPath;
import cli.CliHelp;
import cli.LintMain;
import cli.diagnostics.ModuleStatCommand;
import cli.ffi.AuditMain;
import cli.ffi.CheckMain;
import cli.ffi.ImportMain;
import cli.ffi.ProjectMain;
import compiler.core.Paths;
import editor.debug.DebugAdapterMain;
import editor.lsp.LspMain;
import platform.ProcessStatus;
import project.Sdk;

/**
 * The entry point of Haxeon built ahead of time to C (`haxeon-aot`, `build.AotCompiler`): one executable for the CLI and for
 * every role in which the CLI runs the compiler, chosen by the first argument.
 *
 *   haxeon-aot cli ARGUMENTS  the CLI (`cli.Cli`), which the `haxeon` launcher runs (native/haxeon_main.c)
 *   haxeon-aot serve STATE    a compile server (`cli.CompilerServer`), as `hl worker.hl STATE`
 *   haxeon-aot lsp            the language server on standard input and output (`LspMain`), as `haxeon lsp`
 *   haxeon-aot debug-adapter  the debug adapter on standard input and output (`DebugAdapterMain`), as `haxeon debug-adapter`
 *   haxeon-aot lint ...       the lint rules that need the compiler's analysis (`LintMain`), as `haxeon lint` runs them
 *   haxeon-aot ffi-import ... the C and C++ header importer (`ImportMain`), as `haxeon ffi import`
 *   haxeon-aot ffi-audit ...  the cross-target C ABI auditor (`AuditMain`), as `haxeon ffi audit`
 *   haxeon-aot ffi-check ...  the HXI direct-call report (`CheckMain`), as `haxeon ffi check`
 *   haxeon-aot ffi-project ... the Haxe generated for HXI interfaces (`ProjectMain`), as `haxeon ffi project`
 *   haxeon-aot hl-stat ...    what a HashLink module is made of (`cli.diagnostics.ModuleStatCommand`), as `haxeon hl-stat`
 *   haxeon-aot ARGUMENTS      one compile (`compiler.driver.CompilerMain`), as `hl compiler.hl ARGUMENTS`
 *
 * The compiler's own arguments are options (`--entry=...`) and source paths, never these words. Under the JIT each role is a
 * bytecode build of its own, so that none starts by compiling the others' code; ahead of time that costs nothing, and one
 * executable is what a release ships. The CLI and the compiler are built from the same sources, so one stamp says whether
 * the executable is current for both.
 */
class CompilerExecutable {
	/** The CLI's bytecode beside the VM, which the native build publishes (`HAXEON_CLI_BYTECODE` in CMakeLists.txt). */
	static inline final CLI_BYTECODE = "haxeon-cli.hl";

	static function main():Void {
		var arguments = Environment.arguments();
		switch arguments.length == 0 ? "" : arguments[0] {
			case "cli":
				cli(arguments.slice(1));
			case "serve":
				cli.CompilerServer.run(arguments.slice(1));
			case "lsp":
				Environment.exit(LspMain.run(arguments.slice(1)));
			case "debug-adapter":
				Environment.exit(DebugAdapterMain.run(arguments.slice(1)));
			case "lint":
				Environment.exit(LintMain.run(arguments.slice(1)));
			case "ffi-import":
				Environment.exit(ImportMain.run(arguments.slice(1)));
			case "ffi-audit":
				Environment.exit(AuditMain.run(arguments.slice(1)));
			case "ffi-check":
				Environment.exit(CheckMain.run(arguments.slice(1)));
			case "ffi-project":
				Environment.exit(ProjectMain.run(arguments.slice(1)));
			case "hl-stat":
				Environment.exit(ModuleStatCommand.run(arguments.slice(1)));
			case _:
				Environment.exit(compiler.driver.CompilerMain.run(arguments));
		}
	}

	/**
	 * The CLI, when this executable is current; else the CLI's bytecode on the VM, as the launcher runs it without the executable,
	 * so an edit to the CLI in a checkout never runs an older CLI. The launcher has set the environment the CLI reads (`HAXEON_SDK`).
	 */
	static function cli(arguments:Array<String>):Void {
		var home = Sdk.current();
		// Help and the version need only the sources they print to be unchanged, not the whole compiler to be walked.
		if (home != null && !(informational(arguments) && AotCompiler.informationCurrent(home))) {
			var sources = new build.AotCompiler.SourcesDigest(home, null, null),
				digest = sources.matching(AotCompiler.executable(home), AotCompiler.stamp(home));
			if (digest == null) {
				var vm = HashLinkPath.compilerVm(home);
				Environment.exit(ProcessStatus.run(vm[0],
					vm.slice(1).concat([Paths.join([HashLinkPath.directory(home), CLI_BYTECODE])]).concat(arguments)));
			} else
				AotCompiler.rememberVerified(home, sources.compilerSource, digest);
		}
		Cli.run(arguments);
	}

	/** Whether `arguments` of the CLI only print help or the version (`cli.Cli.run`), and run no compiler. */
	static function informational(arguments:Array<String>):Bool
		return switch arguments {
			case ["--help" | "-h" | "help" | "--version" | "version"]: true;
			case ["help", _]: true;
			case [command, "--help" | "-h"]: CliHelp.command(command) != null;
			case _: false;
		};
}
