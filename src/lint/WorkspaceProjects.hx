package lint;

import build.WorkspaceManifest;
import compiler.core.Paths;
import platform.HostFiles;
import project.PackageResolver;
import project.ProjectDiscovery;
import project.ResolvedPackage;
import workspace.WorkspaceFiles;

/** A project the typed workspace rules type as a whole. */
typedef LintedProject = {
	final name:String;
	final manifestPath:String;
}

/**
 * The projects the typed rules check over a whole workspace (`TypedLint.findWorkspace`), for the command line, which gives such a
 * rule the files that enable it: `select` says which of them the projects reach, and by which paths to ask for those alone.
 */
class WorkspaceProjects {
	final workspace:WorkspaceManifest;
	final files:WorkspaceFiles;
	final resolver = new PackageResolver(
	#if wasm
	new project.sources.PathSourceAcquirer()
	#else
	ProjectDiscovery.sourceAcquirer(false)
	#end
	, true);

	/** The sources each manifest's project and its packages hold, by the manifest's path. */
	final sourcesByManifest:Map<String, Array<String>> = [];

	final canonicalPaths:Map<String, String> = [];

	public function new(workspaceFile:String, files:WorkspaceFiles) {
		workspace = WorkspaceManifest.load(workspaceFile);
		this.files = files;
	}

	/**
	 * The projects `rule` checks in `workspace`: those it lists, each manifest once. For `unreachable` also the local packages of its
	 * `[dependencies]`, so that a library no project lists judges its own sources.
	 */
	public static function of(rule:String, workspace:WorkspaceManifest, files:WorkspaceFiles):Array<LintedProject> {
		var projects:Array<LintedProject> = [], seen:Map<String, Bool> = [];
		for (member in workspace.projects) {
			var manifest = Paths.normalize(HostFiles.exists(member.manifestPath)
				? HostFiles.fullPath(member.manifestPath) : member.manifestPath);
			if (!seen.exists(manifest)) {
				seen.set(manifest, true);
				projects.push({name: member.name, manifestPath: member.manifestPath});
			}
		}
		if (rule != "unreachable")
			return projects;
		var dependencies:Array<LintedProject> = [];
		for (name => source in workspace.dependencies) {
			var directory:Null<String> = switch source {
				case Path(path) | Workspace(path): path;
				default: null;
			};
			if (directory == null)
				continue;
			var resolved = Paths.isAbsolute(directory) ? directory : Paths.join([workspace.root, directory]),
				manifest = Paths.join([resolved, "haxeon.toml"]);
			if (!HostFiles.exists(manifest))
				continue;
			var full = Paths.normalize(HostFiles.fullPath(manifest));
			if (seen.exists(full) || files.excludes(full))
				continue;
			seen.set(full, true);
			dependencies.push({name: name, manifestPath: full});
		}
		dependencies.sort((left, right) -> std.Comparison.compare(left.name, right.name));
		return projects.concat(dependencies);
	}

	/**
	 * Splits `enabled`, the workspace's sources that `rule` is to check, into those its projects reach and the `rest`. `paths` are the
	 * filters that make a workspace run report on the reached ones alone: a directory stands for its files where the run would
	 * report on no other file below it, so that one command line holds them.
	 */
	public function select(rule:String, enabled:Array<String>):{paths:Array<String>, rest:Array<String>} {
		var reached:Map<String, Bool> = [];
		for (project in of(rule, workspace, files))
			for (source in sourcesOf(project.manifestPath))
				reached.set(source, true);
		var wanted:Map<String, Bool> = [], rest:Array<String> = [];
		for (file in enabled)
			if (reached.exists(file))
				wanted.set(file, true);
			else
				rest.push(file);
		// The directories that hold a file the run would report on and must not.
		var mixed:Map<String, Bool> = [];
		for (file in reached.keys()) {
			if (wanted.exists(file) || files.excludes(file) || files.excludedRules(file).indexOf(rule) >= 0)
				continue;
			var directory = Paths.directory(file);
			while (within(directory) && !mixed.exists(directory)) {
				mixed.set(directory, true);
				directory = Paths.directory(directory);
			}
		}
		var paths:Map<String, Bool> = [];
		for (file in wanted.keys()) {
			var path = file, directory = Paths.directory(file);
			while (within(directory) && !mixed.exists(directory)) {
				path = directory;
				directory = Paths.directory(directory);
			}
			paths.set(path, true);
		}
		var sorted = [for (path in paths.keys()) path];
		std.Comparison.sort(sorted);
		return {paths: sorted, rest: rest};
	}

	/** Whether `directory` is the workspace's or lies below it. */
	function within(directory:String):Bool
		return directory == files.root || directory.startsWith(files.root + "/");

	function sourcesOf(manifestPath:String):Array<String> {
		var known = sourcesByManifest.get(manifestPath);
		if (known != null)
			return known;
		var project = ProjectDiscovery.resolveWith(resolver, manifestPath, null, null, false),
			sources:Array<String> = [];
		function add(pkg:ResolvedPackage):Void
			for (source in pkg.sources)
				if (source.endsWith(".hx"))
					sources.push(canonical(source));
		add(project.rootPackage);
		for (pkg in project.packages.packages)
			add(pkg);
		sourcesByManifest.set(manifestPath, sources);
		return sources;
	}

	function canonical(path:String):String {
		var known = canonicalPaths.get(path);
		if (known != null)
			return known;
		var full = Paths.normalize(HostFiles.exists(path) ? HostFiles.fullPath(path) : path);
		canonicalPaths.set(path, full);
		return full;
	}
}
