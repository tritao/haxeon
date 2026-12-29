package cli;

import build.NativeTargetSupport;
import build.ProjectBuild;
import cli.CliBuildOptions.BuildOptions;
import compiler.core.Paths;
import compiler.core.UsageError;
import compiler.formatter.Formatter;
import compiler.formatter.ProjectFormat;
import lint.LintCommand;
import platform.Console;
import platform.HostFiles;
import platform.Target;
import project.PackageManifest;
import project.ResolvedProject;
import project.Sdk;
import std.document.Document;
import std.fs.Files;
import std.io.Stdio;
import std.time.Clock;
import workspace.SourceFiles;
import workspace.WorkspaceFiles;

/** What formatting a file gave: its text, or why it was left as it is. */
private enum FormatOutcome {
	Formatted(text:String);
	Refused(message:String);
}

/** Formatting, type-checking, API documentation and compile-server lint commands. */
class CliDocAndFormatCommands {
	/** `haxeon lint`'s option to lint every typed rule in a process of its own, never in a compile server (`lintInCheckServer`). */
	public static inline final NO_SERVER = "--no-server";

	/**
	 * `haxeon fmt [--check] PATH... | --workspace FILE [PATH...] | --stdin [PATH]`. A `.hxon` file is formatted as an HXON document
	 * and any other as Haxeon; a directory stands for the files of both under it. `--workspace` formats the files `haxeon lint
	 * --workspace` lints and the documents beside them (`WorkspaceFiles`), only those PATHs name or hold when there are any.
	 * Each source is formatted with its project's setting (ProjectFormat: the nearest `format` section of a haxeon.toml or
	 * workspace file above it, else tabs and 120 columns); HXON has one layout. --stdin formats what it reads as the file PATH,
	 * which need not exist, or as Haxeon in the current directory.
	 */
	public static function fmt(arguments:Array<String>):Int {
		var check = false, stdin = false, workspace:Null<String> = null, paths:Array<String> = [], index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--check")
				check = true;
			else if (argument == "--stdin")
				stdin = true;
			else if (argument == "--workspace") {
				if (index >= arguments.length)
					throw new UsageError('Option "--workspace" requires a value');
				workspace = arguments[index++];
			} else if (argument.startsWith("--workspace="))
				workspace = argument.removePrefix("--workspace=");
			else if (argument.startsWith("-"))
				throw new UsageError('Unknown fmt option "$argument" (indentation and line width come from the [format] section of haxeon.toml)');
			else
				paths.push(argument);
		}
		if (stdin && workspace != null)
			throw new UsageError('haxeon fmt --stdin cannot be combined with --workspace');
		if (stdin && paths.length > 1)
			throw new UsageError('haxeon fmt --stdin takes one path, the file its input is formatted as');
		if (!stdin && workspace == null && paths.length == 0)
			throw new UsageError('haxeon fmt requires a file path, --workspace FILE or --stdin');
		var projects = new ProjectFormat();
		if (stdin) {
			var source = Stdio.stdin().readAll().unwrap().toString(), path = paths.length == 0 ? "<stdin>" : paths[0];
			switch formatFile(path, source, projects) {
				case Formatted(text):
					if (check)
						return text == source ? 0 : 1;
					print(text);
					return 0;
				case Refused(message):
					Console.writeError(message + "\n");
					return 2;
			}
		}
		var files:Array<String>;
		if (workspace == null)
			files = SourceFiles.expand(paths, [SourceFiles.HAXEON, SourceFiles.HXON]);
		else {
			var found = WorkspaceFiles.load(workspace);
			files = found.sources(paths).concat(found.documents(paths));
		}
		var status = 0;
		for (path in files) {
			var source = HostFiles.readText(path);
			switch formatFile(path, source, projects) {
				case Refused(message):
					Console.writeError(message + "\n");
					status = 2;
				case Formatted(text) if (text == source):
				case Formatted(text):
					if (check) {
						println('Would reformat $path');
						if (status == 0)
							status = 1;
					} else
						HostFiles.writeText(path, text);
			}
		}
		return status;
	}

	/** `source`, the text of `path`, formatted as what the path names: an HXON document or Haxeon. */
	static function formatFile(path:String, source:String, projects:ProjectFormat):FormatOutcome {
		if (path.endsWith(SourceFiles.HXON))
			// A file is formatted by itself: what it imports is not read, and need not be there.
			return switch Document.parse(source).andThen(document -> document.format()) {
				case Ok(formatted): Formatted(formatted.source);
				case Err(problem): Refused('Cannot format $path: ${problem.describe(source)}');
			};
		var location = Paths.isAbsolute(path) ? path : Paths.join([Files.workingDirectory().toString(), path]);
		try {
			var formatted = Formatter.format(source, projects.forFile(location), null, null, path);
			return formatted == null
				? Refused('Cannot format $path: it does not lex or its brackets do not balance') : Formatted(formatted);
		} catch (error:compiler.formatter.TokenPreservation.TokenMismatch) {
			return Refused(error.message);
		}
	}

	/**
	 * What `haxeon doc --standard-library` builds: a program with no sources of its own, whose description is the standard
	 * library's, each module of it (`--api-standard-library`), written to `build/api.json` in the directory it was run from unless
	 * `--output` says where. The standard library requires its documentation, as a package that says so does, and its `std`
	 * package is strictly null-safe, as a Haxeon package is by default; the compatibility modules beside it (Haxe's API) are not.
	 */
	public static function standardLibraryProgram():ProgramProject {
		var directory = ProgramProject.directory("standard-library", null, "doc");
		return new ProgramProject(directory,
			PackageManifest.program("standard-library", null, [], [directory], true, [], null, [],
			[new compiler.NullSafetyRule("std", compiler.NullSafetyRule.NullSafetyMode.Strict)], true));
	}

	/**
	 * Lints `files` with `rule`, a rule a compile server lints (`CompilerServerProtocol.LINT_RULES`), in the session `haxeon check`
	 * keeps for their project: the project is built as the check builds it, and the check's compile server, started as the check
	 * starts it when none runs, lints in place of checking (`CompilerClient.lint`), so what the last check or lint typed is not
	 * typed again. The files must all be sources of one host program: the nearest haxeon.toml above each is the
	 * same, and names an entry. Null, having printed no finding, when they are not, when no server lints them (none could start,
	 * `HAXEON_COMPILER_SERVER` asks for none or a one-shot one, or a file is not a source of the checked program), or when the
	 * project does not build: the command then lints in a process of its own (`LintMain`), which finds each file's project.
	 */
	public static function lintInCheckServer(rule:String, files:Array<String>):Null<Int> {
		if (compiler.driver.CompilerServerProtocol.LINT_RULES.indexOf(rule) < 0 || files.length == 0)
			return null;
		var manifest:Null<String> = null;
		for (file in files) {
			var nearest = LintCommand.nearestManifest(file);
			if (nearest == null || (manifest != null && nearest != manifest))
				return null;
			manifest = nearest;
		}
		if (manifest == null)
			return null;
		var started = Clock.unixTime() * 1000.0,
			project:Null<ResolvedProject> = try Cli.discoverProject(manifest, null,
				false) catch (_:Exception) null;
		if (project == null || project.manifest.entry == null)
			return null;
		var target = Target.parse(project.manifest.target);
		if (!target.equals(Target.detectHost()))
			return null;
		var cwd = Files.workingDirectory().toString(),
			linted:compiler.driver.CompilerServerProtocol.LintRequest = {
				rule: rule,
				files: [for (file in files) {absolute: Cli.resolvePath(file, cwd), display: file}]
			},
			lint = new build.execution.CompilerClient.ServedLint(arguments -> Lint(arguments, linted)),
			status = checkBuild(CliBuildOptions.parse([]), project, target, Clock.unixTime() * 1000.0 - started, null,
				lint);
		return lint.served ? status : null;
	}

	/**
	 * Lints `files`, sources of any of a workspace's projects, or without them the projects `workspaceFile` lists, narrowed to `paths`
	 * and under the `[lint]` of `policy`, with `rule` in a compile server that keeps what it typed for the next rule and the next
	 * lint (`CompilerServerProtocol.LintWorkspace`). Null, having printed no finding, when no server lints them, as for
	 * `lintInCheckServer`: the command then lints in a process of its own. `ahead` has those the command started.
	 */
	public static function lintInWorkspaceServer(rule:String, workspaceFile:String, files:Null<Array<String>>,
			paths:Array<String>, policy:Null<String>, ahead:LintAhead):Null<Int> {
		var request = workspaceLint(rule, workspaceFile, files, paths, policy);
		return request == null ? null : ahead.take(request);
	}

	/** The `LintAhead` of the workspace `workspaceFile`. */
	public static function lintAhead(workspaceFile:String):LintAhead
		return new LintAhead(Cli.haxeonHome(),
			Paths.directory(Cli.resolvePath(workspaceFile, Files.workingDirectory().toString())));

	/** What `lintInWorkspaceServer` asks for `rule`, or null for a rule no server lints. */
	public static function workspaceLint(rule:String, workspaceFile:String, files:Null<Array<String>>,
			paths:Array<String>,
			policy:Null<String>):Null<compiler.driver.CompilerServerProtocol.WorkspaceLintRequest> {
		var rules = files == null ? compiler.driver.CompilerServerProtocol.PROJECT_LINT_RULES
			: compiler.driver.CompilerServerProtocol.WORKSPACE_LINT_RULES;
		if (rules.indexOf(rule) < 0)
			return null;
		var cwd = Files.workingDirectory().toString(),
			workspace = Cli.resolvePath(workspaceFile, cwd);
		return {
			rule: rule,
			stdlib: Cli.resolvePath(Sdk.stdlib(Cli.haxeonHome()), cwd),
			files: files == null ? null : [
				for (file in files)
					{absolute: Cli.resolvePath(file, cwd), display: file}
			],
			workspace: files != null ? null : {
				file: workspace,
				paths: [for (path in paths) Cli.resolvePath(path, cwd)],
				policy: policy == null ? null : Cli.resolvePath(policy, cwd)
			}
		};
	}

	/**
	 * `haxeon check`: types the project's program as a build would, for any target, and reports its diagnostics without writing a
	 * module. Only the compile runs, with the FFI imports it reads; it shares the build's compiler session, so a check after a
	 * build, or a build after a check, reuses what the other typed. With `describe` it is `haxeon doc`, which also writes the
	 * API model of the project's own modules, or of the standard library's (`--standard-library`), to `--output` (default
	 * `build/api.json`, of the project or of the directory it was run from).
	 */
	public static function check(options:BuildOptions, project:ResolvedProject, target:Target, resolutionMs:Float,
			describe:Bool = false):Int {
		requireCheckOptions(options, describe ? "doc" : "check", describe);
		var api:Null<build.LoweringContext.ApiDescription> = !describe ? null : {
			output: options.output != null ? Cli.resolvePath(options.output, Cli.invokedFrom) : Paths.join([
				options.standardLibrary
					? Paths.join([Cli.invokedFrom, "build"]) : ProjectBuild.outputDirectory(project, false),
				"api.json"
			]),
			standardLibrary: options.standardLibrary
		};
		var webHost = webHostOf(project, target);
		var started = CliBuildCommands.announceBuild(options, project,
			target.isWasm() ? target.toString() : (target.isAndroid() ? "android" : "host"),
			options.buildMode, true),
			status = checkBuild(options, project, target, resolutionMs, api, null, webHost);
		CliBuildCommands.reportBuilt(options, api == null ? null : api.output, status, started,
			describe ? null : "No errors");
		return status;
	}

	/** Refuses the build options that `haxeon check`, or `haxeon doc` with `describe`, has no use for. */
	public static function requireCheckOptions(options:BuildOptions, name:String, describe:Bool):Void {
		if (options.plan || options.explain || options.compilerOnly || options.watch || options.restart
			|| options.patchable || options.strictLive || options.gcConcurrentMark || options.wasmMemoryStats
			|| options.wasmGcAllocationCount || options.profile || options.compilerProfilePort != null || options.quiet
			|| (options.output != null && !describe) || options.device != null
			|| options.gradleInputs != null || options.runtimeArguments.length > 0)
			throw new UsageError('haxeon $name takes only --project, --target, --build-mode, --define, -W, --warnings-as-errors, --jobs, --timings, -v, --color'
				+ (describe ? ', --diagnostic-format and --output' : ' and --diagnostic-format')
				+ '. See \'haxeon $name --help\'.');
	}

	/** The web host a check of `project` for `target` compiles against, or null; an unsupported native target is an error. */
	public static function webHostOf(project:ResolvedProject, target:Target):Null<String> {
		var webHost = target.isWasm() && project.manifest.app != null ? AppRunner.webHost(project,
			Cli.haxeonHome(), target) : null;
		NativeTargetSupport.validate(project, target, webHost != null, target.isWasm());
		return webHost;
	}

	/**
	 * Builds `project` as `haxeon check` does, or `haxeon doc` with `api`, or, with `lint`, as the check does up to its compile,
	 * which lints in the check's session instead (`lintInCheckServer`): the same compile request either way, so both reach the
	 * same compile server and session.
	 */
	public static function checkBuild(options:BuildOptions, project:ResolvedProject, target:Target, resolutionMs:Float,
			api:Null<build.LoweringContext.ApiDescription>,
			lint:Null<build.execution.CompilerClient.ServedLint>,
			?webHost:String):Int {
		// Nothing is written there: it names the check's source list, beside the build's, in the build's directory.
		var output = Paths.join([
			ProjectBuild.outputDirectory(project, false),
			api != null ? "doc" : "check",
			"main"
		]);
		return ProjectBuild.build(project, Cli.haxeonHome(), output, {
			defines: options.defines,
			warnings: options.warnings,
			warningsAsErrors: options.warningsAsErrors,
			buildCache: options.buildCache,
			jobs: options.jobs,
			timings: options.timings,
			resolutionMs: resolutionMs,
			scope: Check,
			developmentMetadata: options.buildMode == "development",
			target: target,
			style: options.style,
			webHost: webHost,
			// An app's exports are checked as its build compiles them; a check writes no managed runner.
			webRunner: project.manifest.app != null ? AppRunner.ejectedRunner(project, "web") : null,
			api: api,
			lint: lint
		});
	}
}
