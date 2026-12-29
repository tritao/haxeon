package cli;

import build.AotCompiler;
import build.HashLinkPath;
import build.execution.DigestStore;
import build.shader.ShaderBuild;
import cli.diagnostics.AllocationReport;
import cli.diagnostics.HeapInspector;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import compiler.driver.ResponseFile;
import lint.LintCommand;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.Target;
import project.PackageManifest;
import project.ProjectDiscovery;
import project.ResolvedProject;
import project.Sdk;
import std.fs.Files;
import std.process.Environment;

/** Project-facing build and launch commands for Haxeon applications. */
class Cli {
	/** The directory the user started the CLI from: a launched program runs in its project's directory and learns this one from `HAXEON_INVOKED_FROM`. */
	public static var invokedFrom = "";

	/** Environment for a launched program: where the user started it from, unless the caller already said. */
	public static function launchEnvironment():Map<String, String> {
		var environment = new Map<String, String>(),
			existing = Environment.variable("HAXEON_INVOKED_FROM");
		if (existing == null || existing == "")
			environment.set("HAXEON_INVOKED_FROM", invokedFrom);
		return environment;
	}

	public static function main():Void
		run(Environment.arguments());

	/** The CLI with `arguments` (a command and its own), from the VM (`main`) or the executable built ahead of time. */
	public static function run(arguments:Array<String>):Void {
		invokedFrom = Files.workingDirectory().toString();
		while (invokedFrom.byteLength() > 1 && invokedFrom.endsWith("/"))
			invokedFrom = invokedFrom.removeSuffix("/");
		if (arguments.length == 0) {
			usage();
			Environment.exit(2);
		}

		var command = arguments.shift();
		if (command == null)
			throw new InternalError("Missing command");
		var help = requestedHelp(command, arguments);
		if (help != null) {
			println(help);
			Environment.exit(0);
		}
		try {
			var status = switch command {
				case "create": ProjectCreator.run(arguments, haxeonHome());
				case "migrate": CliProjectCommands.migrate(arguments);
				case "add": CliProjectCommands.add(arguments);
				case "install": CliProjectCommands.install(arguments);
				case "update": CliProjectCommands.update(arguments);
				case "tree": CliProjectCommands.tree(arguments);
				case "why": CliProjectCommands.why(arguments);
				case "identity-path": IdentityPath.run(arguments, args -> CliBuildCommands.build(args, Build));
				case "publish": CliProjectCommands.publish(arguments);
				case "package": CliProjectCommands.packageCommand(arguments);
				case "doctor": CliToolchainCommands.doctor(arguments);
				case "setup": CliToolchainCommands.setup(arguments);
				case "platforms": CliToolchainCommands.platforms(arguments);
				case "devices": CliToolchainCommands.devices(arguments);
				case "fmt": CliDocAndFormatCommands.fmt(arguments);
				case "lint":
					var stdlib = Sdk.stdlib(haxeonHome()),
						server = arguments.indexOf(CliDocAndFormatCommands.NO_SERVER) < 0,
						// The files are then those of its projects, which are typed together.
						workspace = arguments.indexOf("--workspace") >= 0,
						ahead:Null<LintAhead> = null;
					function aheadOf(workspaceFile:String):LintAhead
						return ahead ?? (ahead = CliDocAndFormatCommands.lintAhead(workspaceFile));
					LintCommand.run([for (argument in arguments) if (argument != CliDocAndFormatCommands.NO_SERVER)
						argument],
						stdlib,
						(rule, files,
						fix) -> (server && !fix ? CliDocAndFormatCommands.lintInCheckServer(rule, files) : null)
						?? runCompilerRole("lint", "cli.LintMain",
						['--stdlib=$stdlib'].concat(fix ? ["--fix"] : workspace
						? ["--projects"] : []).concat([rule]).concat(files)),
						(rule, workspaceFile, filterPaths,
						policyFile) -> (server
						? CliDocAndFormatCommands.lintInWorkspaceServer(rule, workspaceFile, null, filterPaths,
						policyFile, aheadOf(workspaceFile)) : null)
						?? runCompilerRole("lint", "cli.LintMain",
						['--stdlib=$stdlib', '--workspace=$workspaceFile']
						.concat(policyFile == null ? [] : ['--layering=$policyFile'])
						.concat([rule]).concat(filterPaths)),
						(rule, workspaceFile, files) -> server
						? CliDocAndFormatCommands.lintInWorkspaceServer(rule, workspaceFile, files, [], null,
						aheadOf(workspaceFile)) : null,
						!server ? null
						: (workspaceFile, policyFile, rules) -> aheadOf(workspaceFile).start([for (planned in rules) {
							var request = CliDocAndFormatCommands.workspaceLint(planned.rule, workspaceFile,
								planned.files, planned.paths, planned.files == null ? policyFile : null);
							if (request != null) request;
						}]));
				case "build": CliBuildCommands.build(arguments, Build);
				case "check" if (LibraryCheck.requested(arguments)): LibraryCheck.run(arguments);
				case "check": CliBuildCommands.build(arguments, Check);
				case "doc" if (CliWorkspaceDoc.requested(arguments)): CliWorkspaceDoc.run(arguments);
				case "doc": CliBuildCommands.build(arguments, Doc);
				case "test": CliBuildCommands.build(arguments, Test);
				case "clean": CliProjectCommands.clean(arguments);
				case "run" if (arguments.length > 0 && ScriptRun.isScript(arguments[0])):
					CliBuildCommands.runScript(arguments[0], arguments.slice(1));
				case "run" if (arguments.length > 1 && arguments[0] == "--compat=haxe"
					&& ScriptRun.isScript(arguments[1])):
					CliBuildCommands.runScript(arguments[1], arguments.slice(2), true);
				case "run": CliBuildCommands.build(arguments, Run);
				case "workspace": CliProjectCommands.workspaceCommand(arguments);
				case "heap" if (arguments.length > 0 && arguments[0] == "allocations"):
					AllocationReport.run(arguments.slice(1));
				case "heap": HeapInspector.run(arguments);
				case "hl-stat": runCompilerRole("hl-stat", "cli.diagnostics.ModuleStatCommand", arguments);
				case "lsp": languageServer(arguments);
				case "debug-adapter": debugAdapter(arguments);
				case "ffi": ffi(arguments);
				case "dev": cli.dev.DevCommand.run(arguments, haxeonHome());
				case "__generate-shaders": ShaderBuild.run(arguments, haxeonHome());
				case "version", "--version": version();
				case "help" if (arguments.length > 0): commandHelp(arguments.join(" "));
				case "help", "--help", "-h": usage();
				case "--compat=haxe" if (arguments.length > 0 && ScriptRun.isScript(arguments[0])):
					CliBuildCommands.runScript(arguments[0], arguments.slice(1), true);
				case _ if (ScriptRun.isScript(command)): CliBuildCommands.runScript(command, arguments);
				case _ if (HaxeArguments.isHaxeArgument(command))
					: CliBuildCommands.haxeCommandLine([command].concat(arguments));
				case _:
					unknownCommand(command);
					2;
			};
			// Digests a command made outside a build (`doctor`, `lsp`, `dev aot-compiler`) are kept for the next.
			DigestStore.saveShared();
			Environment.exit(status);
		} catch (error:Exception) {
			Console.writeError("haxeon: " + (expectedFailure(error) ? "" : "internal error: ") + Std.string(error)
				+ "\n");
			Environment.exit(exitStatus(error));
		}
	}

	/**
	 * A failure the CLI reports for what the user asked or has (a usage error, a missing file, a failed step), not a bug in it:
	 * the CLI's own errors and the runtime's I/O errors. Any other exception (a haxe.exceptions one, say) is a bug.
	 */
	static function expectedFailure(error:Exception):Bool
		return (error is haxe.ValueException) || (error is UsageError)
			|| (error is InternalError)
			|| (error is compiler.core.Diagnostic.CompileError)
			|| (error is compiler.formatter.TokenPreservation.TokenMismatch);

	/** 2 for a usage error, 1 for a failure, 70 (EX_SOFTWARE) for an error the CLI did not expect. */
	static function exitStatus(error:Exception):Int
		return ((error is UsageError)
			|| (error is compiler.formatter.TokenPreservation.TokenMismatch))
			? 2 : (expectedFailure(error) ? 1 : 70);

	/** `haxeon ffi import|audit|sync|check|project ...`: C/C++ header importer, ABI auditor, sync and HXI tools. */
	static function ffi(arguments:Array<String>):Int {
		var command = arguments.length == 0 ? "" : arguments.shift();
		return switch command {
			case "import": runCompilerRole("ffi-import", "cli.ffi.ImportMain", arguments);
			case "audit": runCompilerRole("ffi-audit", "cli.ffi.AuditMain", arguments);
			case "sync": FfiSyncCommand.run(arguments);
			case "check": runCompilerRole("ffi-check", "cli.ffi.CheckMain", arguments);
			case "project": runCompilerRole("ffi-project", "cli.ffi.ProjectMain", arguments);
			case _: throw new UsageError('Usage: haxeon ffi import|audit|sync|check|project ... (unknown ffi command "$command")');
		};
	}

	/**
	 * Runs a tool that carries the compiler with it (the language server, the typed lint rules, the FFI tools, hl-stat), with the
	 * command's standard streams and directory, and returns its status. This CLI does not contain them, which would make
	 * every command's start several times slower. It runs `role` of the compiler's program (`cli.CompilerExecutable`) when
	 * one is current (`build.AotCompiler.program`: the executable built ahead of time, or a release's compiler bytecode);
	 * else, in a checkout, the entry point `main` as a HashLink build of its own, from the tool cache (`haxeon dev tool-path`).
	 */
	public static function runCompilerRole(role:String, main:String, arguments:Array<String>):Int {
		var home = haxeonHome(), program = AotCompiler.program(home);
		if (program != null)
			return ResponseFile.launch(arguments,
				passed -> ProcessRunner.runStep(program.command[0],
				program.command.slice(1).concat([role]).concat(passed)));
		if (Sdk.isRelease(home))
			throw new InternalError('This Haxeon release has no current compiler to run (${AotCompiler.bytecode(home)}); '
				+ "install the release again");
		var tools = new cli.dev.ToolArtifacts(Sdk.requireSource(home, "This command"));
		return ResponseFile.launch(arguments, passed -> tools.run({
			main: main,
			classPaths: [],
			defines: []
		}, passed));
	}

	/** `haxeon lsp`: the language server, given its SDK's standard library. */
	static function languageServer(arguments:Array<String>):Int {
		var home = haxeonHome();
		return runCompilerRole("lsp", "editor.lsp.LspMain", ['--stdlib=${Sdk.stdlib(home)}'].concat(arguments));
	}

	/** `haxeon debug-adapter`: the debug adapter, given the command that builds the projects it launches. */
	static function debugAdapter(arguments:Array<String>):Int
		return runCompilerRole("debug-adapter", "editor.debug.DebugAdapterMain",
			['--haxeon=${HashLinkPath.executable(haxeonHome(), "haxeon")}'].concat(arguments));

	/** `path` as the user would type it: relative to the directory the command was run from when it lies below it. */
	public static function displayPath(path:String):String {
		var normalized = Paths.normalize(path), base = Paths.normalize(invokedFrom);
		return normalized.startsWith(base + "/") ? normalized.removePrefix(base + "/") : normalized;
	}

	public static function discoverProject(manifestPath:String, ?target:Target,
			requireNativeInputs:Bool = true):ResolvedProject
		return ProjectDiscovery.resolve(manifestPath, target, false, null, requireNativeInputs);

	public static function lockfilePath(manifestPath:String):String
		return ProjectDiscovery.lockfilePath(manifestPath);

	/** Haxeon's home: the SDK the launcher runs from (`Sdk.current`). */
	public static function haxeonHome():String {
		var home = Sdk.current();
		if (home == null)
			throw new InternalError("HAXEON_SDK is not set; run the CLI through its launcher (bin/haxeon, scripts/haxeon in a checkout)");
		return home;
	}

	/** The manifest `--project` names: the file, or the haxeon.toml of the directory (PackageManifest.find). */
	public static function projectManifest(projectPath:String):String {
		var path = resolvePath(projectPath, Files.workingDirectory().toString());
		if (HostFiles.isDirectory(path))
			return PackageManifest.pathIn(path);
		if (Paths.extension(path).toLowerCase() == "json")
			throw new UsageError('$path: ${PackageManifest.JSON_NAME} is no longer supported directly; run "haxeon migrate" to convert it to ${PackageManifest.TOML_NAME}');
		return path;
	}

	public static function resolvePath(path:String, base:String):String {
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([base, path]));
	}

	public static function executableSuffix():String
		return HostSystem.isWindows() ? ".exe" : "";

	/** Resolves help before dispatch, without consuming options forwarded to a script or tool. */
	static function requestedHelp(command:String, arguments:Array<String>):Null<String> {
		if (arguments.length > 1 && (arguments[1] == "--help" || arguments[1] == "-h")) {
			var subcommand = CliHelp.command(command + " " + arguments[0]);
			if (subcommand != null)
				return subcommand;
		}
		var help = CliHelp.command(command);
		if (help == null)
			return null;
		var forwards = ["lsp", "debug-adapter", "ffi", "dev", "heap", "lint", "help"].indexOf(command) >= 0
			|| (command == "run" && arguments.length > 0 && ScriptRun.isScript(arguments[0]));
		for (argument in (forwards ? arguments.slice(0, 1) : arguments)) {
			if (argument == "--")
				break;
			if (argument == "--help" || argument == "-h")
				return help;
		}
		return null;
	}

	/** One line for a mistyped command, with the closest command when there is one. */
	static function unknownCommand(name:String):Void {
		var suggestion = CliHelp.suggestion(name);
		Console.writeError('haxeon: unknown command "$name"'
			+ (suggestion == null ? "." : '; did you mean "$suggestion"?') + " See 'haxeon --help'.\n");
	}

	static function commandHelp(name:String):Int {
		var help = CliHelp.command(name);
		if (help == null) {
			unknownCommand(name);
			return 2;
		}
		println(help);
		return 0;
	}

	/** `haxeon version`: this CLI's version, the checkout's commit, which names the compiler, and the VM's version. */
	static function version():Int {
		var home = haxeonHome(),
			source = Sdk.source(home),
			released = Sdk.field(home, "commit"),
			commit = source == null ? {status: released == null ? 1 : 0,
				output: released == null ? "" : released} : ProcessRunner.capture("git",
				["-C", source, "rev-parse", "--short=12", "HEAD"]),
			hashlink = ProcessRunner.capture(Paths.join([HashLinkPath.directory(home), "hl" + executableSuffix()]),
				["--version"]);
		println('haxeon ${project.PackageCompatibility.CURRENT_HAXEON} (compiler '
			+ (commit.status == 0 ? commit.output.trim() : "unknown") + ", HashLink "
			+ (hashlink.status == 0 ? hashlink.output.trim() : "unknown") + ")");
		return 0;
	}

	static function usage(status:Int = 0):Int {
		println(CliHelp.overview());
		return status;
	}
}
