package cli;

import build.ProjectBuild;
import build.WorkspaceManifest;
import build.execution.AtomicFile;
import build.execution.CompilerClient;
import build.provider.FfiProvider;
import cli.CliBuildOptions.BuildOptions;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import compiler.driver.CompilerBatch;
import compiler.driver.Verbosity;
import platform.BuildOutput;
import platform.HostFiles;
import platform.Target;
import project.PackageManifest;
import project.ResolvedPackage;
import project.ResolvedProject;
import project.sources.PackageSource;
import runtime.NumberText;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.fs.Files;
import std.text.Format;
import std.time.Clock;

/** A package `haxeon doc --workspace` describes. */
private typedef DescribedPackage = {
	final name:String;
	final manifestPath:String;
	final project:ResolvedProject;
	final target:Target;

	/** Where its description goes: `<name>.json` in the output directory. */
	final output:String;
}

/** What one described package's compile was asked, for the batch that runs them all. */
private typedef DocRequest = {
	final described:DescribedPackage;
	final arguments:Array<String>;
	final log:String;
}

/**
 * `haxeon doc --output-dir DIR` with `--workspace PATH`, `--from-project PATH` or several `--project PATH`: the description
 * `haxeon doc` writes of each of many packages, as `DIR/<package>.json`, from one compiler process that keeps what the packages
 * share (`compiler.driver.SharedChecks`).
 */
class CliWorkspaceDoc {
	/** The options that ask for many descriptions. */
	static final OPTIONS = ["--workspace", "--from-project", "--output-dir"];

	/** Whether the arguments of `haxeon doc` ask for the descriptions of many packages. */
	public static function requested(arguments:Array<String>):Bool {
		for (argument in arguments) {
			if (argument == "--")
				return false;
			if (OPTIONS.indexOf(argument.split("=")[0]) >= 0)
				return true;
		}
		return false;
	}

	public static function run(arguments:Array<String>):Int {
		var workspacePath:Null<String> = null,
			outputDirectory:Null<String> = null,
			fromProjects:Array<String> = [],
			projects:Array<String> = [],
			rest:Array<String> = [],
			index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++],
				parts = argument.splitOnce("="),
				name = parts == null ? argument : parts.before;
			if (OPTIONS.indexOf(name) < 0 && name != "--project") {
				rest.push(argument);
				continue;
			}
			if (parts == null && index >= arguments.length)
				throw new UsageError('Option "$name" requires a value');
			var value = parts == null ? arguments[index++] : parts.after;
			if (value == "")
				throw new UsageError('Option "$name" requires a value');
			switch name {
				case "--workspace": workspacePath = value;
				case "--from-project": fromProjects.push(value);
				case "--output-dir": outputDirectory = value;
				default: projects.push(value);
			}
		}
		if (outputDirectory == null)
			throw new UsageError('haxeon doc of many packages requires "--output-dir DIR", which gets a <package>.json for each');
		if (workspacePath == null && fromProjects.length == 0 && projects.length == 0)
			workspacePath = WorkspaceManifest.find(Files.workingDirectory().toString());
		if (workspacePath == null && fromProjects.length == 0 && projects.length == 0)
			throw new UsageError('"--output-dir" takes the packages to describe from "--workspace PATH", "--from-project PATH" or "--project PATH"');
		var options = CliBuildOptions.parse(rest);
		CliDocAndFormatCommands.requireCheckOptions(options, "doc", true);
		if (options.output != null)
			throw new UsageError('"--output" names one description; "--output-dir" is where those of many packages go');
		if (options.standardLibrary)
			throw new UsageError('Option "--standard-library" describes the standard library alone: it takes no "--output-dir"');
		if (options.selfHosted)
			throw new UsageError('Option "--self-hosted" describes one project at a time: it takes no "--output-dir"');
		BuildOutput.color = options.style.color;
		var packages = new DocPackages(options, Cli.resolvePath(outputDirectory, Cli.invokedFrom));
		if (workspacePath != null)
			packages.addWorkspace(WorkspaceManifest.load(Cli.resolvePath(workspacePath,
				Files.workingDirectory().toString())));
		for (path in fromProjects)
			packages.addReached(Cli.projectManifest(path));
		for (path in projects)
			packages.addNamed(Cli.projectManifest(path));
		return describe(options, packages.described());
	}

	static function describe(options:BuildOptions, packages:Array<DescribedPackage>):Int {
		if (packages.length == 0)
			throw new UsageError("No package with Haxe sources to describe");
		var started = Clock.unixTime(), minimal = !options.quiet && options.verbosity.atLeast(Verbosity.Minimal);
		if (minimal)
			BuildOutput.line('Describing ${packages.length} packages\u2026');
		FfiProvider.syncProjectsAudits([for (described in packages) described.project],
			options.frozenFfi || FfiProvider.isCiEnvironment(),
			args -> Cli.runCompilerRole("ffi-audit", "cli.ffi.AuditMain", args), Cli.displayPath,
			options.quiet);
		var work = Paths.join([
			ProjectBuild.outputDirectory(packages[0].project, false),
			"doc",
			"batch-" + Format.hex(SystemRandom.next(0x3fffffff), 8).toUpperCase()
		]);
		Files.createDirectory(work).unwrap();
		var status = try answer(options, packages, work, minimal) catch (error:Exception) {
			FileTree.removeAll(work).unwrap();
			throw error;
		};
		FileTree.removeAll(work).unwrap();
		if (minimal && status == 0) {
			var tenths = Math.round((Clock.unixTime() - started) * 10);
			BuildOutput.line('Described ${packages.length} packages in ${(tenths / 10).toInt()}.${tenths % 10} s');
		}
		return status;
	}

	/** Builds what each package's compile reads, then compiles them all in one process. */
	static function answer(options:BuildOptions, packages:Array<DescribedPackage>, work:String, minimal:Bool):Int {
		var requests:Array<DocRequest> = [],
			failed:Array<String> = [],
			worst = 0,
			command:Null<String> = null,
			sources:Null<build.AotCompiler.SourcesDigest> = null;
		for (described in packages) {
			var status = CliDocAndFormatCommands.checkBuild(options, described.project, described.target, 0,
				{output: described.output,
				standardLibrary: false,
				collect: (program, compiler, arguments) -> {
					command = program;
					sources = compiler;
					requests.push({
						described: described,
						arguments: arguments,
						log: Paths.join([work, requests.length + ".log"])
					});
				}
			}, null, CliDocAndFormatCommands.webHostOf(described.project, described.target));
			if (status != 0) {
				failed.push(described.name);
				worst = status;
			}
		}
		var program = command, compiler = sources;
		if (program != null && compiler != null) {
			var batch = Paths.join([work, "requests"]);
			AtomicFile.writeText(batch, CompilerBatch.text([
				for (request in requests)
					{log: request.log, arguments: request.arguments}
			]));
			var ended = CompilerClient.sharedBatch(program, compiler, batch,
				ProjectBuild.outputDirectory(packages[0].project, false)),
				statuses = HostFiles.exists(batch + ".status") ? HostFiles.readText(batch + ".status").split("\n") : [];
			if (statuses.length <= requests.length)
				throw new InternalError('The compiler ended with status $ended before it described every package');
			for (position in 0...requests.length) {
				var request = requests[position],
					status = NumberText.parseIntPrefix(statuses[position]) ?? 1,
					output = HostFiles.exists(request.log) ? HostFiles.readText(request.log).trimEnd() : "";
				if (output != "")
					BuildOutput.error(output);
				if (status != 0) {
					failed.push(request.described.name);
					worst = status;
				} else if (minimal)
					BuildOutput.line('  ${request.described.name}  ${Cli.displayPath(request.described.output)}');
			}
		}
		if (failed.length > 0)
			BuildOutput.error('haxeon doc: ${failed.length} of ${packages.length} packages failed: ${failed.join(", ")}');
		return worst;
	}
}

/** Chooses the packages to describe, and resolves each as the project `haxeon doc` in its directory would. */
private class DocPackages {
	final options:BuildOptions;
	final outputDirectory:String;
	final requestedTarget:Null<Target>;

	/** Each resolved project, by its manifest. */
	final resolved:Map<String, ResolvedProject> = [];

	/** The manifests to describe. */
	final chosen:Map<String, Bool> = [];

	public function new(options:BuildOptions, outputDirectory:String) {
		this.options = options;
		this.outputDirectory = outputDirectory;
		requestedTarget = options.target == null ? null : CliBuildOptions.parseTarget(options.target);
	}

	/**
	 * The local packages of a workspace: those its `[dependencies]` name, its member projects, and every one they depend on.
	 * A program (a manifest with an entry) and a project of tests are described only where something depends on them.
	 */
	public function addWorkspace(workspace:WorkspaceManifest):Void {
		var listed:Array<String> = [for (member in workspace.projects) Paths.normalize(member.manifestPath)],
			names = [for (name in workspace.dependencies.keys()) name];
		std.Comparison.sort(names);
		for (name in names)
			switch workspace.dependencies.get(name) {
				case Path(path) | Workspace(path):
					listed.push(Paths.normalize(Cli.projectManifest(Cli.resolvePath(path, workspace.root))));
				case _:
			}
		for (manifestPath in listed)
			choose(manifestPath);
	}

	/** Every local package the project depends on, and the project itself unless it is a program. */
	public function addReached(manifestPath:String):Void
		choose(Paths.normalize(manifestPath));

	public function addNamed(manifestPath:String):Void {
		var normalized = Paths.normalize(manifestPath);
		if (!hasSources(resolve(normalized).rootPackage))
			throw new UsageError('$normalized: the package has no Haxe sources to describe');
		chosen.set(normalized, true);
	}

	function choose(manifestPath:String):Void {
		var project = resolve(manifestPath), root = project.rootPackage;
		for (dependency in project.packages.packages)
			if (dependency.name != root.name && isLocal(dependency) && hasSources(dependency))
				chosen.set(Paths.normalize(dependency.manifestPath), true);
		if (project.manifest.entry == null && hasSources(root)
			&& TestEntry.discover(root.sources, project.manifest.defines).length == 0)
			chosen.set(manifestPath, true);
	}

	static function isLocal(resolvedPackage:ResolvedPackage):Bool
		return switch resolvedPackage.source {
			case Path(_) | Workspace(_): true;
			case Git(_, _) | Registry(_, _, _) | Haxelib(_, _): false;
		};

	static function hasSources(resolvedPackage:ResolvedPackage):Bool {
		for (source in resolvedPackage.sources)
			if (source.endsWith(".hx"))
				return true;
		return false;
	}

	function resolve(manifestPath:String):ResolvedProject {
		var known = resolved.get(manifestPath);
		if (known != null)
			return known;
		if (!HostFiles.exists(manifestPath))
			throw new UsageError('Project file not found: $manifestPath');
		var project = CliBuildCommands.resolveProject(options, manifestPath, requestedTarget, false);
		resolved.set(manifestPath, project);
		return project;
	}

	/** The chosen packages, by name. */
	public function described():Array<DescribedPackage> {
		var byName:Map<String, DescribedPackage> = [], names:Array<String> = [];
		for (manifestPath in chosen.keys()) {
			var project = resolve(manifestPath), name = project.rootPackage.name, known = byName.get(name);
			if (known != null)
				throw new UsageError('Two packages are named "$name", and would be described in one file: ${known.manifestPath} and $manifestPath');
			var directory = options.buildDirectory;
			if (directory != null)
				project = project.withBuildDirectory(Paths.join([directory, fileName(name)]), directory);
			names.push(name);
			byName.set(name, {
				name: name,
				manifestPath: manifestPath,
				project: project,
				target: requestedTarget ?? Target.parse(project.manifest.target),
				output: Paths.join([outputDirectory, fileName(name) + ".json"])
			});
		}
		std.Comparison.sort(names);
		var result:Array<DescribedPackage> = [];
		for (name in names) {
			var described = byName.get(name);
			if (described != null)
				result.push(described);
		}
		return result;
	}

	/** A package's name as a file's: a scoped one (`@scope/name`) has a slash. */
	static function fileName(name:String):String
		return name.replace("/", "-");
}
